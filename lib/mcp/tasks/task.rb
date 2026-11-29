# frozen_string_literal: true

require "time"

module MCP
  module Tasks
    # The stored state of one task: an immutable value that a `Store` replaces wholesale on every change.
    #
    # Wire members (`Task` and the status-specific `DetailedTask` members of the specification):
    # - `task_id`, `status`, `status_message`, `created_at` / `last_updated_at` (`Time`), `ttl_ms` (Integer, or nil for
    #   unlimited), `poll_interval_ms`.
    # - `result`: the final result of the request (for `tools/call`, the `CallToolResult` Hash), present once `completed`.
    # - `error`: the JSON-RPC error object (`code`, `message`, optional `data`), present once `failed`.
    # - `input_requests`: the outstanding server-to-client requests while `input_required`, keyed like SEP-2322 `inputRequests`.
    #
    # Server-side members, never sent to the client:
    # - `input_responses`: answers received through `tasks/update` and not yet handed to the work.
    # - `request_state`: the `requestState` of the `input_required` result that parked the task, handed back to
    #   the work with the answers (SEP-2322 deterministic replay).
    # - `answered_keys`: every `inputRequests` key answered so far, since a key MUST be unique over the task's lifetime.
    # - `owner`: the principal the task is bound to (see `Manager`), or nil when it was created unauthenticated.
    Task = Struct.new(
      :task_id,
      :status,
      :status_message,
      :created_at,
      :last_updated_at,
      :ttl_ms,
      :poll_interval_ms,
      :result,
      :error,
      :input_requests,
      :input_responses,
      :request_state,
      :answered_keys,
      :owner,
      keyword_init: true,
    ) do
      def initialize(**kwargs)
        super
        self.input_requests ||= {}
        self.input_responses ||= {}
        self.answered_keys ||= []
        freeze
      end

      # A copy with `changes` applied. `last_updated_at` moves to now unless `changes` sets it.
      def with(**changes)
        Task.new(**to_struct_hash.merge(last_updated_at: Time.now.utc).merge(changes))
      end

      def terminal?
        Tasks.terminal?(status)
      end

      # Whether the task's TTL, counted from creation, has elapsed at `now`.
      def expired?(now = Time.now)
        return false if ttl_ms.nil?

        now >= created_at + (ttl_ms / 1000.0)
      end

      # Whether `principal` may see this task: a task created unauthenticated is reachable by its (unguessable) id alone,
      # one created by an authenticated principal only by that same principal.
      def visible_to?(principal)
        owner.nil? || owner == principal
      end

      # The `Task` members, as `CreateTaskResult` and every other shape share them. `ttlMs` is always present,
      # since the specification makes it required and nullable (null meaning unlimited).
      def to_h
        base = {
          taskId: task_id,
          status: status,
          statusMessage: status_message,
          createdAt: format_time(created_at),
          lastUpdatedAt: format_time(last_updated_at),
        }.compact
        base[:ttlMs] = ttl_ms
        base[:pollIntervalMs] = poll_interval_ms if poll_interval_ms
        base
      end

      # The `DetailedTask` for the current status, as `tasks/get` and `notifications/tasks` carry it:
      # `inputRequests` while `input_required`, `result` once `completed`, `error` once `failed`.
      def to_detailed_h
        detailed = to_h
        case status
        when Status::INPUT_REQUIRED
          detailed[:inputRequests] = input_requests.transform_values { |entry| { method: entry[:method], params: entry[:params] }.compact }
        when Status::COMPLETED
          detailed[:result] = result
        when Status::FAILED
          detailed[:error] = error
        end
        detailed
      end

      # The `CreateTaskResult` for the task: the `Task` members plus `resultType: "task"`.
      def to_create_result_h
        to_h.merge(resultType: RESULT_TYPE)
      end

      private

      def to_struct_hash
        members.zip(values).to_h
      end

      def format_time(time)
        time&.utc&.iso8601(3)
      end
    end
  end
end
