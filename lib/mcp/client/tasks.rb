# frozen_string_literal: true

require "set"
require_relative "../tasks"

module MCP
  class Client
    # Raised by `await_task` when the task is still not terminal after its `timeout:`.
    class TaskTimeoutError < StandardError
      attr_reader :task

      def initialize(message, task:)
        super(message)
        @task = task
      end
    end

    # Client side of the Tasks extension (SEP-2663), mixed into `MCP::Client`: `get_task`, `update_task`, `cancel_task`,
    # and `await_task`.
    #
    # A client opts in by declaring the extension in its capabilities, which the modern lifecycle sends on every request:
    #
    #   client.connect(capabilities: { extensions: MCP::Tasks.capability })
    #
    # From then on `call_tool` may answer with a `CreateTaskResult` (`MCP::Tasks.create_task_result?(response["result"])`)
    # instead of a `CallToolResult`; `await_task` polls it to the end.
    module Tasks
      # Polling interval used when the server suggests none (seconds).
      DEFAULT_POLL_INTERVAL_SECONDS = 1.0

      # Sends `tasks/get` and returns the `DetailedTask` result Hash (string keys): `status`, plus `result` once
      # `completed`, `error` once `failed`, and `inputRequests` while `input_required`.
      #
      # @raise [ServerError] `-32602` when the task does not exist (or expired), `-32021` when the connection
      #   did not declare the extension.
      def get_task(task_id, meta: nil, cancellation: nil)
        task_request(MCP::Methods::TASKS_GET, { taskId: task_id }, meta: meta, cancellation: cancellation)
      end

      # Sends `tasks/update` with answers to some or all of the task's outstanding `inputRequests`, keyed identically.
      # The server acknowledges with an empty result; the task's new status is observed through `get_task`.
      def update_task(task_id, input_responses:, meta: nil, cancellation: nil)
        task_request(MCP::Methods::TASKS_UPDATE, { taskId: task_id, inputResponses: input_responses }, meta: meta, cancellation: cancellation)
      end

      # Sends `tasks/cancel`. Cancellation is cooperative: the server acknowledges, and the task may still end
      # `completed` or `failed` if the work finished first.
      def cancel_task(task_id, meta: nil, cancellation: nil)
        task_request(MCP::Methods::TASKS_CANCEL, { taskId: task_id }, meta: meta, cancellation: cancellation)
      end

      # Polls a task until it reaches a terminal status and returns that final `DetailedTask` Hash, honoring the
      # server's `pollIntervalMs`. Accepts a task id or the `CreateTaskResult` Hash `call_tool` returned.
      #
      # While the task is `input_required`, each `inputRequests` entry not yet answered is fulfilled through the handler
      # registered with `on_elicitation`, `on_sampling`, or `on_roots` (the same ones the SEP-2322 driver uses) and the answers
      # are sent with `tasks/update`; an entry without a handler raises `InputRequiredError`, leaving the task for
      # the caller to answer with `update_task`.
      #
      # @param timeout [Numeric, nil] Seconds to wait before raising `TaskTimeoutError`; nil waits indefinitely.
      def await_task(task, timeout: nil, cancellation: nil)
        task_id = task.is_a?(Hash) ? task["taskId"] || task[:taskId] : task
        raise ArgumentError, "await_task needs a task id or a CreateTaskResult" unless task_id.is_a?(String)

        deadline = timeout && monotonic_now + timeout
        answered = Set.new

        loop do
          current = get_task(task_id, cancellation: cancellation)
          return current if MCP::Tasks.terminal?(current["status"])

          if current["status"] == MCP::Tasks::Status::INPUT_REQUIRED
            pending = (current["inputRequests"] || {}).reject { |key, _| answered.include?(key) }
            unless pending.empty?
              responses = fulfill_input_requests(pending, current)
              update_task(task_id, input_responses: responses, cancellation: cancellation)
              answered.merge(responses.keys)
              next
            end
          end

          interval = current["pollIntervalMs"].is_a?(Numeric) ? current["pollIntervalMs"] / 1000.0 : DEFAULT_POLL_INTERVAL_SECONDS
          if deadline
            remaining = deadline - monotonic_now
            raise TaskTimeoutError.new("Task #{task_id} did not finish within #{timeout} seconds", task: current) if remaining <= 0

            interval = [interval, remaining].min
          end
          cancellation&.raise_if_cancelled!
          sleep(interval)
        end
      end

      private

      def task_request(method, params, meta:, cancellation:)
        response = request(method: method, params: params, meta: meta, cancellation: cancellation, raise_on_input_required: false)
        result = response.is_a?(Hash) ? response["result"] : nil
        raise ValidationError, "#{method} response has no result object" unless result.is_a?(Hash)

        result
      end

      def monotonic_now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
