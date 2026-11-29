# frozen_string_literal: true

module MCP
  module Tasks
    # The default `Store`: tasks in a Hash guarded by a Mutex, so they live only as long as the process and are
    # reachable only from it. That suits stdio servers and single-process HTTP servers (stateful or stateless,
    # as long as every request reaches the same process); a deployment spread over several processes needs a store
    # they all share.
    #
    # Expired tasks are deleted when they are next read, and swept on every `create`.
    class InMemoryStore < Store
      def initialize
        super
        @tasks = {}
        @mutex = Mutex.new
        @changed = ConditionVariable.new
      end

      def create(task)
        @mutex.synchronize do
          raise ArgumentError, "task #{task.task_id} already exists" if @tasks.key?(task.task_id)

          sweep_expired
          @tasks[task.task_id] = task
          @changed.broadcast
          task
        end
      end

      def get(task_id)
        @mutex.synchronize { @tasks[task_id] }
      end

      def update(task_id)
        @mutex.synchronize do
          current = @tasks[task_id]
          next unless current

          replacement = yield(current)
          next unless replacement

          @tasks[task_id] = replacement
          @changed.broadcast
          replacement
        end
      end

      def delete(task_id)
        @mutex.synchronize do
          removed = @tasks.delete(task_id)
          @changed.broadcast if removed
          removed
        end
      end

      # Returns as soon as any task changes, or after `timeout` seconds.
      def wait_for_change(_task_id, timeout)
        @mutex.synchronize { @changed.wait(@mutex, timeout) }
      end

      # The number of tasks held, expired ones included until they are swept.
      def size
        @mutex.synchronize { @tasks.size }
      end

      private

      def sweep_expired
        now = Time.now
        @tasks.delete_if { |_id, task| task.expired?(now) }
      end
    end
  end
end
