# frozen_string_literal: true

module MCP
  module Tasks
    # The task a tool is running under, as `server_context.task` exposes it to the work (nil outside a task).
    class TaskContext
      attr_reader :task_id

      def initialize(task_id:, manager:, cancellation:)
        @task_id = task_id
        @manager = manager
        @cancellation = cancellation
      end

      # Sets the task's `statusMessage`, which `tasks/get` reports to the client (for example progress
      # descriptions while `working`; the specification allows it to be shown to the user or model).
      def update_status(message)
        @manager.update_status_message(@task_id, message)
      end

      # The current stored state of the task, or nil once it is gone.
      def current
        @manager.store.find(@task_id)
      end

      # Whether the client cancelled the task (`tasks/cancel`). Cancellation is cooperative: long-running work
      # should check this, or call `server_context.raise_if_cancelled!`, and stop early.
      def cancelled?
        @cancellation.cancelled?
      end
    end
  end
end
