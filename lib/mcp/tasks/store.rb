# frozen_string_literal: true

module MCP
  module Tasks
    # Where tasks live between the request that creates one and the polls that follow it.
    #
    # A store implements four storage primitives over immutable `Task` values, and inherits the task lifecycle
    # (`complete`, `fail`, `cancel`, `request_input`, `resolve_input`, ...) built on top of them, so the transition rules
    # of the specification are enforced the same way whatever backs the store:
    #
    # - `create(task)`: persists a new task and returns it. It MUST NOT return before a `get` for the task's id would find it,
    #   from any process that shares the store: the server answers `CreateTaskResult` as soon as it returns, and the
    #   specification forbids answering before the task is durably created.
    # - `get(task_id)`: the stored `Task`, or nil.
    # - `update(task_id) { |task| ... }`: atomically replaces the task with the block's return value and returns it;
    #   a block returning nil leaves the task unchanged and `update` returns nil. Returns nil without calling the block
    #   when there is no such task. A database-backed store maps this onto a transaction or a compare-and-set loop.
    # - `delete(task_id)`: removes the task.
    #
    # `wait_for_change(task_id, timeout)` is optional: background work waiting for `tasks/update` answers calls it between
    # reads, and the default simply sleeps for `timeout`, so a shared store is polled. `InMemoryStore` wakes waiters
    # as soon as a task changes.
    #
    # A stateless or multi-process deployment needs a store every server process can reach (a database, a cache):
    # `tasks/get` for a task may arrive at a different process than the one that created it. The work itself runs
    # in the process that created the task.
    class Store
      def create(task)
        raise NotImplementedError, "#{self.class} must implement create(task)"
      end

      def get(task_id)
        raise NotImplementedError, "#{self.class} must implement get(task_id)"
      end

      def update(task_id, &block)
        raise NotImplementedError, "#{self.class} must implement update(task_id) { |task| ... }"
      end

      def delete(task_id)
        raise NotImplementedError, "#{self.class} must implement delete(task_id)"
      end

      def wait_for_change(_task_id, timeout)
        sleep(timeout)
      end

      # The task, or nil when there is none or its TTL has elapsed. An expired task is deleted on the way:
      # the specification lets a server discard a task once its TTL is over.
      def find(task_id)
        task = get(task_id)
        return unless task
        return task unless task.expired?

        delete(task_id)
        nil
      end

      # Sets the `statusMessage` of a task that is not terminal. Returns the updated task, or nil.
      def update_status_message(task_id, message)
        update(task_id) do |task|
          task.with(status_message: message) unless task.terminal?
        end
      end

      # Stores the final result (`completed`). A task that is already terminal keeps its outcome.
      def complete(task_id, result, status_message: nil)
        terminate(task_id, status: Status::COMPLETED, result: result, status_message: status_message)
      end

      # Stores the JSON-RPC error that ended the task (`failed`). A task that is already terminal keeps its outcome.
      def fail(task_id, error, status_message: nil)
        terminate(task_id, status: Status::FAILED, error: error, status_message: status_message)
      end

      # Moves a task that is not terminal to `cancelled`. Returns the updated task, or nil when the task was already
      # terminal (cancelling a finished task changes nothing) or does not exist.
      def cancel(task_id, status_message: nil)
        terminate(task_id, status: Status::CANCELLED, status_message: status_message)
      end

      # Parks a `working` task on client input: the entries are added to the outstanding `inputRequests` and the status
      # becomes `input_required`. `request_state` is kept for the work's next run. Every key MUST be new for the task,
      # since the specification makes keys unique over a task's lifetime; a reused key raises `ArgumentError`.
      def request_input(task_id, input_requests, request_state: nil)
        update(task_id) do |task|
          next unless task.status == Status::WORKING

          reused = input_requests.keys & (task.answered_keys + task.input_requests.keys)
          raise ArgumentError, "inputRequests keys must be unique over the task's lifetime: #{reused.join(", ")}" unless reused.empty?

          task.with(
            status: Status::INPUT_REQUIRED,
            input_requests: task.input_requests.merge(input_requests).freeze,
            request_state: request_state,
          )
        end
      end

      # Records answers delivered through `tasks/update`. Only keys currently outstanding are taken: the specification
      # asks servers to ignore keys never issued, already answered, or superseded. A partial set leaves the task
      # in `input_required`; once nothing is outstanding it goes back to `working`. Returns the updated task, or nil
      # when nothing was taken.
      def resolve_input(task_id, input_responses)
        update(task_id) do |task|
          next unless task.status == Status::INPUT_REQUIRED

          accepted = input_responses.each_with_object({}) do |(key, response), taken|
            taken[key.to_s] = response if task.input_requests.key?(key.to_s)
          end
          next if accepted.empty?

          outstanding = task.input_requests.reject { |key, _| accepted.key?(key) }.freeze
          task.with(
            status: outstanding.empty? ? Status::WORKING : Status::INPUT_REQUIRED,
            input_requests: outstanding,
            input_responses: task.input_responses.merge(accepted).freeze,
            answered_keys: (task.answered_keys + accepted.keys).freeze,
          )
        end
      end

      private

      def terminate(task_id, status:, result: nil, error: nil, status_message: nil)
        update(task_id) do |task|
          next if task.terminal?

          task.with(
            status: status,
            result: result,
            error: error,
            status_message: status_message || task.status_message,
            input_requests: {}.freeze,
          )
        end
      end
    end
  end
end
