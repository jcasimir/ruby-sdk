# frozen_string_literal: true

module MCP
  module Tasks
    # What a tool handler returns from `server_context.run_task` when the work was handed to a task:
    # the server answers the `tools/call` with this task's `CreateTaskResult` (`resultType: "task"`).
    class CreateTaskResult
      attr_reader :task

      def initialize(task)
        @task = task
        freeze
      end

      def task_id
        @task.task_id
      end

      def to_h
        @task.to_create_result_h
      end
    end
  end
end
