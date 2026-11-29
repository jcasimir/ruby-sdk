# frozen_string_literal: true

require "digest"
require "securerandom"
require_relative "../cancellation"
require_relative "../cancelled_error"

module MCP
  module Tasks
    # The server side of the Tasks extension: pass one to `MCP::Server.new(tasks:)`. It creates tasks in its `store`,
    # runs their work in the background through its `executor`, and serves `tasks/get`, `tasks/update`, and `tasks/cancel`.
    #
    # @example
    #   tasks = MCP::Tasks::Manager.new(
    #     store: MCP::Tasks::InMemoryStore.new,
    #     ttl_ms: 15 * 60 * 1000,
    #     poll_interval_ms: 2_000,
    #   )
    #   server = MCP::Server.new(name: "jobs", tools: [ReportTool], tasks: tasks)
    #
    # Tasks are bound to the principal of the access token that created them (issuer and subject, or client id) when
    # the request was bearer-authenticated, and `tasks/*` requests from any other principal are answered as if the task did
    # not exist. A task created without authentication is reachable by its id alone, which is generated with
    # `SecureRandom.uuid` so it cannot be guessed.
    class Manager
      # One hour, the TTL the specification's examples use.
      DEFAULT_TTL_MS = 3_600_000
      DEFAULT_POLL_INTERVAL_MS = 1_000

      # Background work re-reads a task parked on input at least this often (seconds), whatever the store.
      MAX_INPUT_WAIT_SECONDS = 1.0

      attr_reader :store, :ttl_ms, :poll_interval_ms

      # @param store [MCP::Tasks::Store] Where tasks are kept. Defaults to a new `InMemoryStore`.
      # @param ttl_ms [Integer, nil] The `ttlMs` of new tasks, counted from creation; nil for unlimited.
      # @param poll_interval_ms [Integer, nil] The `pollIntervalMs` suggested to clients; nil to suggest none.
      # @param executor [#call, nil] Runs a task's work: called with a block, it must run the block on another thread
      #   (or fiber) and return without waiting for it. Defaults to `Thread.new`; pass a thread pool's `post` to bound
      #   how many tasks run at once.
      def initialize(store: InMemoryStore.new, ttl_ms: DEFAULT_TTL_MS, poll_interval_ms: DEFAULT_POLL_INTERVAL_MS, executor: nil)
        unless ttl_ms.nil? || (ttl_ms.is_a?(Integer) && ttl_ms > 0)
          raise ArgumentError, "ttl_ms must be nil or a positive Integer"
        end
        unless poll_interval_ms.nil? || (poll_interval_ms.is_a?(Integer) && poll_interval_ms > 0)
          raise ArgumentError, "poll_interval_ms must be nil or a positive Integer"
        end

        @store = store
        @ttl_ms = ttl_ms
        @poll_interval_ms = poll_interval_ms
        @executor = executor || ->(&work) { Thread.new(&work) }
        @cancellations = {}
        @listeners = []
        @mutex = Mutex.new
      end

      # Registers a callable invoked with the `Task` after every change this manager makes. `MCP::Server` uses it
      # to send `notifications/tasks` on `subscriptions/listen` streams.
      #
      # @api private
      def add_listener(&listener)
        @mutex.synchronize { @listeners << listener }
      end

      # Creates a task and runs `work` for it in the background, returning the created `Task` once the store holds it.
      #
      # `work` is called with `task_context:`, `cancellation:`, `input_responses:`, and `request_state:` and returns
      # the request's final result (a Hash), or an `MCP::Server::InputRequiredResult` to ask the client for input:
      # the task then goes to `input_required` with those `inputRequests`, and once `tasks/update` has answered all of them
      # `work` is called again with every answer received so far and the result's `requestState` (the deterministic
      # replay of SEP-2322, applied to the task). A `MCP::Server::RequestHandlerError` raised by `work` fails the task with
      # that JSON-RPC error; any other exception fails it with an internal error.
      #
      # @api private
      def start(auth_info:, client_capabilities:, report_exception:, &work)
        now = Time.now.utc
        task = @store.create(Task.new(
          task_id: SecureRandom.uuid,
          status: Status::WORKING,
          created_at: now,
          last_updated_at: now,
          ttl_ms: @ttl_ms,
          poll_interval_ms: @poll_interval_ms,
          owner: principal(auth_info),
        ))
        cancellation = Cancellation.new(request_id: task.task_id)
        @mutex.synchronize { @cancellations[task.task_id] = cancellation }
        notify(task)

        begin
          @executor.call do
            perform(task.task_id, cancellation, client_capabilities, report_exception, work)
          end
        rescue => e
          # The work never started, so the task would stay `working` until it expires.
          unregister(task.task_id)
          fail_task(task.task_id, internal_error_object("Internal error starting task"))
          report_exception.call(e, { task_id: task.task_id })
        end

        task
      end

      # The task, or nil when it does not exist, has expired, or belongs to another principal.
      def find(task_id, auth_info: nil)
        task = @store.find(task_id)
        task if task&.visible_to?(principal(auth_info))
      end

      # Sets a task's `statusMessage`. Returns whether the task was updated.
      def update_status_message(task_id, message)
        apply(@store.update_status_message(task_id, message))
      end

      # Moves a task to `cancelled` (when it is not terminal yet) and signals its work to stop. Returns whether the
      # status changed: a task that already finished keeps its outcome, as the specification allows.
      def cancel(task_id, status_message: "Cancelled by client")
        changed = apply(@store.cancel(task_id, status_message: status_message))
        cancellation = @mutex.synchronize { @cancellations[task_id] }
        cancellation&.cancel(reason: status_message)
        changed
      end

      # `tasks/get`: the `DetailedTask` for the task's current status.
      #
      # @api private
      def handle_get(params, envelope:, auth_info:)
        authorized_task!(params, envelope, auth_info).to_detailed_h
      end

      # `tasks/update`: records the `inputResponses` for keys that are outstanding and acknowledges with an empty result.
      #
      # @api private
      def handle_update(params, envelope:, auth_info:)
        task = authorized_task!(params, envelope, auth_info)
        input_responses = read_key(params, :inputResponses)
        unless input_responses.is_a?(Hash)
          raise invalid_params("Invalid params: inputResponses must be an object", params)
        end

        apply(@store.resolve_input(task.task_id, input_responses))
        {}
      end

      # `tasks/cancel`: cooperative cancellation, acknowledged with an empty result whatever the task's status.
      #
      # @api private
      def handle_cancel(params, envelope:, auth_info:)
        task = authorized_task!(params, envelope, auth_info)
        cancel(task.task_id)
        {}
      end

      # The members of `task_ids` that exist and are visible to the requester, for a `subscriptions/listen` acknowledgement.
      #
      # @api private
      def visible_task_ids(task_ids, auth_info: nil)
        task_ids.uniq.select { |task_id| task_id.is_a?(String) && find(task_id, auth_info: auth_info) }
      end

      private

      def perform(task_id, cancellation, client_capabilities, report_exception, work)
        task_context = TaskContext.new(task_id: task_id, manager: self, cancellation: cancellation)
        input_responses = nil
        request_state = nil

        loop do
          outcome = work.call(
            task_context: task_context,
            cancellation: cancellation,
            input_responses: input_responses,
            request_state: request_state,
          )
          cancellation.raise_if_cancelled!

          unless outcome.is_a?(Server::InputRequiredResult)
            apply(@store.complete(task_id, outcome))
            break
          end

          if outcome.input_requests.nil? || outcome.input_requests.empty?
            # A `requestState`-only result asks to be retried later (SEP-2322 load shedding).
            sleep(poll_seconds)
            request_state = outcome.request_state
            next
          end

          missing = outcome.missing_client_capabilities(client_capabilities)
          unless missing.empty?
            error = Server::MissingRequiredClientCapabilityError.new(missing)
            fail_task(task_id, error_object(error))
            break
          end

          parked = apply(@store.request_input(task_id, outcome.to_h[:inputRequests], request_state: outcome.request_state))
          break unless parked

          resumed = await_input(task_id, cancellation)
          break unless resumed

          input_responses = resumed.input_responses
          request_state = resumed.request_state
        end
      rescue CancelledError
        cancel(task_id)
      rescue Server::RequestHandlerError => e
        report_exception.call(e.original_error || e, { task_id: task_id })
        fail_task(task_id, error_object(e))
      rescue => e
        report_exception.call(e, { task_id: task_id })
        fail_task(task_id, internal_error_object("Internal error"))
      ensure
        unregister(task_id)
      end

      # Waits until every outstanding input request of the task is answered. Returns the task once it is `working` again,
      # or nil when it was cancelled, finished, expired, or deleted meanwhile.
      def await_input(task_id, cancellation)
        loop do
          return if cancellation.cancelled?

          task = @store.find(task_id)
          return if task.nil? || task.terminal?
          return task if task.status == Status::WORKING

          @store.wait_for_change(task_id, [poll_seconds, MAX_INPUT_WAIT_SECONDS].min)
        end
      end

      def fail_task(task_id, error)
        apply(@store.fail(task_id, error, status_message: error[:message]))
      end

      # Notifies the listeners of a task a store operation returned, and reports whether there was one.
      def apply(task)
        return false unless task

        notify(task)
        true
      end

      def notify(task)
        listeners = @mutex.synchronize { @listeners.dup }
        listeners.each do |listener|
          listener.call(task)
        rescue => e
          MCP.configuration.exception_reporter.call(e, { task_id: task.task_id, error: "Task listener failed" })
        end
      end

      def unregister(task_id)
        @mutex.synchronize { @cancellations.delete(task_id) }
      end

      def poll_seconds
        (@poll_interval_ms || DEFAULT_POLL_INTERVAL_MS) / 1000.0
      end

      # The task a `tasks/*` request names, after the checks every one of them shares: the request must declare
      # the extension in its own capabilities (`-32021` otherwise, as the specification requires), `taskId` must be
      # a String, and the task must exist, be unexpired, and be visible to the requester (`-32602` otherwise).
      def authorized_task!(params, envelope, auth_info)
        unless envelope && Tasks.client_supports?(envelope.client_capabilities)
          raise Server::MissingRequiredClientCapabilityError.new(Tasks.required_capabilities, params)
        end

        task_id = read_key(params, :taskId)
        raise invalid_params("Invalid params: taskId must be a string", params) unless task_id.is_a?(String)

        task = find(task_id, auth_info: auth_info)
        raise invalid_params("Failed to retrieve task: Task not found", params) unless task

        task
      end

      def invalid_params(message, params)
        Server::RequestHandlerError.new(
          message,
          params,
          error_type: :invalid_params,
          error_code: JsonRpcHandler::ErrorCode::INVALID_PARAMS,
        )
      end

      # The JSON-RPC error object the request would have been answered with had it run synchronously,
      # built the way `JsonRpcHandler` builds error responses.
      def error_object(error)
        return { code: error.error_code, message: error.message, data: error.error_data }.compact if error.error_code

        code, message = case error.error_type
        when :invalid_request then [JsonRpcHandler::ErrorCode::INVALID_REQUEST, "Invalid Request"]
        when :invalid_params then [JsonRpcHandler::ErrorCode::INVALID_PARAMS, "Invalid params"]
        else [JsonRpcHandler::ErrorCode::INTERNAL_ERROR, "Internal error"]
        end
        { code: code, message: message, data: error.error_data || error.message }
      end

      def internal_error_object(message)
        { code: JsonRpcHandler::ErrorCode::INTERNAL_ERROR, message: message }
      end

      # The principal a task is bound to: the issuer with the subject (or client id) of the access token, or a digest
      # of the token itself when it names neither; nil for an unauthenticated request.
      def principal(auth_info)
        return unless auth_info

        identity = auth_info.subject || auth_info.client_id
        identity ? [auth_info.issuer, identity] : [:token, Digest::SHA256.hexdigest(auth_info.token.to_s)]
      end

      def read_key(hash, key)
        return unless hash.is_a?(Hash)

        value = hash[key.to_sym]
        value.nil? ? hash[key.to_s] : value
      end
    end
  end
end
