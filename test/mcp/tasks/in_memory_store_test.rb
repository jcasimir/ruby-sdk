# frozen_string_literal: true

require "test_helper"

module MCP
  module Tasks
    class InMemoryStoreTest < ActiveSupport::TestCase
      setup do
        @store = InMemoryStore.new
      end

      test "create stores a task that find returns" do
        task = @store.create(new_task("t1"))

        assert_same(task, @store.find("t1"))
        assert_nil(@store.find("missing"))
      end

      test "create refuses a task id that already exists" do
        @store.create(new_task("t1"))

        assert_raises(ArgumentError) { @store.create(new_task("t1")) }
      end

      test "complete stores the result and a terminal task keeps its outcome" do
        @store.create(new_task("t1"))

        completed = @store.complete("t1", { content: [] })
        assert_equal(Status::COMPLETED, completed.status)
        assert_equal({ content: [] }, completed.result)

        assert_nil(@store.fail("t1", { code: -32603, message: "late" }))
        assert_nil(@store.cancel("t1"))
        assert_nil(@store.update_status_message("t1", "late"))
        assert_equal(Status::COMPLETED, @store.find("t1").status)
      end

      test "fail stores the error and uses its message as the status message" do
        @store.create(new_task("t1"))

        failed = @store.fail("t1", { code: -32603, message: "boom" }, status_message: "boom")

        assert_equal(Status::FAILED, failed.status)
        assert_equal({ code: -32603, message: "boom" }, failed.error)
        assert_equal("boom", failed.status_message)
      end

      test "cancel moves a task that is not terminal to cancelled" do
        @store.create(new_task("t1"))

        cancelled = @store.cancel("t1", status_message: "Cancelled by client")

        assert_equal(Status::CANCELLED, cancelled.status)
        assert_equal("Cancelled by client", cancelled.status_message)
      end

      test "transitions bump lastUpdatedAt but keep createdAt" do
        task = @store.create(new_task("t1", created_at: Time.now.utc - 5))

        updated = @store.update_status_message("t1", "halfway")

        assert_equal(task.created_at, updated.created_at)
        assert_operator(updated.last_updated_at, :>, task.last_updated_at)
      end

      test "request_input parks a working task and resolve_input resumes it once every key is answered" do
        @store.create(new_task("t1"))

        parked = @store.request_input("t1", { "a" => elicitation, "b" => elicitation }, request_state: "state-1")
        assert_equal(Status::INPUT_REQUIRED, parked.status)
        assert_equal(["a", "b"], parked.input_requests.keys)
        assert_equal("state-1", parked.request_state)

        partial = @store.resolve_input("t1", { "a" => { action: "accept" } })
        assert_equal(Status::INPUT_REQUIRED, partial.status)
        assert_equal(["b"], partial.input_requests.keys)

        resumed = @store.resolve_input("t1", { b: { action: "decline" } })
        assert_equal(Status::WORKING, resumed.status)
        assert_empty(resumed.input_requests)
        assert_equal({ "a" => { action: "accept" }, "b" => { action: "decline" } }, resumed.input_responses)
        assert_equal(["a", "b"], resumed.answered_keys)
      end

      test "resolve_input ignores keys that are not outstanding" do
        @store.create(new_task("t1"))
        @store.request_input("t1", { "a" => elicitation })

        assert_nil(@store.resolve_input("t1", { "unknown" => { action: "accept" } }))
        assert_equal(["a"], @store.find("t1").input_requests.keys)

        @store.resolve_input("t1", { "a" => { action: "accept" } })
        assert_nil(@store.resolve_input("t1", { "a" => { action: "decline" } }), "an answered key is not taken twice")
        assert_equal({ "a" => { action: "accept" } }, @store.find("t1").input_responses)
      end

      test "request_input refuses a key already used on the task" do
        @store.create(new_task("t1"))
        @store.request_input("t1", { "a" => elicitation })
        @store.resolve_input("t1", { "a" => { action: "accept" } })

        assert_raises(ArgumentError) { @store.request_input("t1", { "a" => elicitation }) }
      end

      test "request_input leaves a terminal task alone" do
        @store.create(new_task("t1"))
        @store.cancel("t1")

        assert_nil(@store.request_input("t1", { "a" => elicitation }))
      end

      test "find deletes a task whose TTL has elapsed" do
        @store.create(new_task("t1", ttl_ms: 1_000, created_at: Time.now.utc - 2))

        assert_nil(@store.find("t1"))
        assert_nil(@store.get("t1"), "the expired task is deleted, not just hidden")
      end

      test "a task without a TTL never expires" do
        @store.create(new_task("t1", ttl_ms: nil, created_at: Time.now.utc - 86_400))

        refute_nil(@store.find("t1"))
      end

      test "create sweeps expired tasks" do
        @store.create(new_task("old", ttl_ms: 1_000, created_at: Time.now.utc - 2))
        @store.create(new_task("new"))

        assert_equal(1, @store.size)
      end

      test "wait_for_change returns as soon as a task changes" do
        @store.create(new_task("t1"))
        waiter = Thread.new do
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          @store.wait_for_change("t1", 5)
          Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
        end
        sleep(0.05)
        @store.update_status_message("t1", "changed")

        assert_operator(waiter.value, :<, 2)
      end

      test "the base Store requires the storage primitives" do
        store = Store.new

        assert_raises(NotImplementedError) { store.create(new_task("t1")) }
        assert_raises(NotImplementedError) { store.get("t1") }
        assert_raises(NotImplementedError) { store.update("t1") { |task| task } }
        assert_raises(NotImplementedError) { store.delete("t1") }
      end

      test "the Task wire shapes carry the status-specific members only" do
        task = new_task("t1", ttl_ms: nil, poll_interval_ms: 500)

        create_result = task.to_create_result_h
        assert_equal("task", create_result[:resultType])
        assert_equal("t1", create_result[:taskId])
        assert(create_result.key?(:ttlMs), "ttlMs is required, and null means unlimited")
        assert_nil(create_result[:ttlMs])
        assert_equal(500, create_result[:pollIntervalMs])
        assert_match(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z\z/, create_result[:createdAt])
        [:result, :error, :inputRequests, :requestState, :ttl, :pollInterval].each do |member|
          refute(create_result.key?(member), "CreateTaskResult must not carry #{member}")
        end

        input_required = task.with(status: Status::INPUT_REQUIRED, input_requests: { "a" => elicitation }, request_state: "s")
        assert_equal({ "a" => elicitation }, input_required.to_detailed_h[:inputRequests])
        refute(input_required.to_detailed_h.key?(:requestState))

        completed = task.with(status: Status::COMPLETED, result: { content: [] })
        assert_equal({ content: [] }, completed.to_detailed_h[:result])
        refute(completed.to_detailed_h.key?(:inputRequests))

        failed = task.with(status: Status::FAILED, error: { code: -32603, message: "x" })
        assert_equal({ code: -32603, message: "x" }, failed.to_detailed_h[:error])
        refute(failed.to_detailed_h.key?(:result))
      end

      private

      def new_task(task_id, ttl_ms: 60_000, poll_interval_ms: nil, created_at: Time.now.utc)
        Task.new(
          task_id: task_id,
          status: Status::WORKING,
          created_at: created_at,
          last_updated_at: created_at,
          ttl_ms: ttl_ms,
          poll_interval_ms: poll_interval_ms,
        )
      end

      def elicitation
        { method: "elicitation/create", params: { message: "?", requestedSchema: { type: "object", properties: {} } } }
      end
    end
  end
end
