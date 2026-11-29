# frozen_string_literal: true

require "test_helper"

module MCP
  class ServerTasksTest < ActiveSupport::TestCase
    PROTOCOL_VERSION = "2026-07-28"
    TASKS_CAPABILITIES = { elicitation: {}, extensions: { "io.modelcontextprotocol/tasks" => {} } }.freeze

    setup do
      @request_id = 0
      @tasks = Tasks::Manager.new(poll_interval_ms: 20)
      @server = Server.new(name: "tasks_test", tasks: @tasks)
      @release = Queue.new

      release = @release
      elicitation = method(:elicitation)
      @server.define_tool(name: "greet", input_schema: { properties: { name: { type: "string" } } }) do |name: "World"|
        Tool::Response.new([{ type: "text", text: "Hello, #{name}!" }])
      end
      @server.define_tool(name: "optional_job", task_support: :optional) do |server_context:|
        server_context.task&.update_status("Running")
        Tool::Response.new([{ type: "text", text: server_context.task ? "done in a task" : "done inline" }])
      end
      @server.define_tool(name: "required_job", task_support: :required) do
        Tool::Response.new([{ type: "text", text: "done" }])
      end
      @server.define_tool(name: "blocking_job", task_support: :optional) do |server_context:|
        loop do
          server_context.raise_if_cancelled!
          break unless release.empty?

          sleep(0.01)
        end
        Tool::Response.new([{ type: "text", text: "released" }])
      end
      @server.define_tool(name: "uncooperative_job", task_support: :optional) do
        release.pop
        Tool::Response.new([{ type: "text", text: "finished anyway" }])
      end
      @server.define_tool(name: "tool_error_job", task_support: :optional) do
        Tool::Response.new([{ type: "text", text: "bad input" }], error: true)
      end
      @server.define_tool(name: "raising_job", task_support: :optional) do
        raise "secret internals"
      end
      @server.define_tool(name: "handler_error_job", task_support: :optional) do
        raise Server::RequestHandlerError.new("Rate limited", nil, error_type: :internal_error, error_code: -32603, error_data: { retryAfter: 1 })
      end
      @server.define_tool(name: "ask_twice", task_support: :optional) do |server_context:|
        first = server_context.input_response("first")
        second = server_context.input_response("second")
        if first.nil? || second.nil?
          requests = {}
          requests[:first] = elicitation.call("First?") unless first
          requests[:second] = elicitation.call("Second?") unless second
          next Server::InputRequiredResult.new(input_requests: requests, request_state: "round-1")
        end

        text = "#{first[:content][:value]} #{second[:content][:value]} #{server_context.request_state}"
        Tool::Response.new([{ type: "text", text: text }])
      end
      @server.define_tool(name: "ask_sampling", task_support: :optional) do
        Server::InputRequiredResult.new(input_requests: { s: { method: "sampling/createMessage", params: { messages: [], maxTokens: 1 } } })
      end
      @server.define_tool(name: "composed") do |server_context:|
        answer = server_context.input_response("name")
        next Server::InputRequiredResult.new(input_requests: { name: elicitation.call("Name?") }) unless answer

        server_context.run_task do |task_server_context|
          suffix = task_server_context.task ? " (task)" : " (inline)"
          Tool::Response.new([{ type: "text", text: "Hello, #{answer[:content][:value]}#{suffix}" }])
        end
      end
      @server.define_tool(name: "composed_required") do |server_context:|
        server_context.run_task(required: true) { Tool::Response.new([{ type: "text", text: "ok" }]) }
      end
    end

    teardown do
      @release << :go
    end

    test "server/discover advertises the extension with empty settings" do
      result = modern_request("server/discover", {})[:result]

      assert_equal({}, result[:capabilities][:extensions]["io.modelcontextprotocol/tasks"])
      refute(result[:capabilities].key?(:tasks), "the 2025-11-25 core `tasks` capability slot is not used")
    end

    test "a server without tasks: neither advertises the extension nor serves tasks/*" do
      server = Server.new(name: "plain")
      server.define_tool(name: "optional_job", task_support: :optional) { Tool::Response.new([{ type: "text", text: "inline" }]) }

      discovered = modern_request("server/discover", {}, server: server)[:result]
      refute(discovered[:capabilities].fetch(:extensions, {}).key?("io.modelcontextprotocol/tasks"))

      result = modern_request("tools/call", { name: "optional_job", arguments: {} }, server: server)[:result]
      assert_equal("complete", result[:resultType])

      error = modern_request("tasks/get", { taskId: "x" }, server: server)[:error]
      assert_equal(JsonRpcHandler::ErrorCode::METHOD_NOT_FOUND, error[:code])
    end

    test "a request that does not declare the extension sees no change" do
      plain = Server.new(name: "tasks_test")
      plain.define_tool(name: "optional_job") do |server_context:|
        Tool::Response.new([{ type: "text", text: server_context.task ? "done in a task" : "done inline" }])
      end
      params = { name: "optional_job", arguments: {} }

      with_tasks = modern_request("tools/call", params, capabilities: {})
      without_tasks = modern_request("tools/call", params, capabilities: {}, server: plain)

      assert_equal(without_tasks[:result], with_tasks[:result])
      assert_equal("done inline", with_tasks[:result][:content][0][:text])
      assert_equal(0, @tasks.store.size)
    end

    test "a legacy session that declared the extension at initialize never gets a task" do
      session = ServerSession.new(server: @server, transport: nil)
      session.handle(legacy_request("initialize", {
        protocolVersion: "2025-11-25",
        clientInfo: { name: "legacy", version: "1" },
        capabilities: { extensions: { "io.modelcontextprotocol/tasks" => {} } },
      }))

      result = session.handle(legacy_request("tools/call", { name: "optional_job", arguments: {} }))[:result]

      assert_equal("done inline", result[:content][0][:text])
      refute(result.key?(:resultType))
      assert_equal(0, @tasks.store.size)
    end

    test "a task_support tool answers an opted-in request with a flat CreateTaskResult" do
      result = modern_request("tools/call", { name: "optional_job", arguments: {} })[:result]

      assert_equal("task", result[:resultType])
      assert_kind_of(String, result[:taskId])
      assert_equal("working", result[:status])
      assert_equal(Tasks::Manager::DEFAULT_TTL_MS, result[:ttlMs])
      assert_equal(20, result[:pollIntervalMs])
      refute(result.key?(:task))
      refute(result.key?(:result))
      refute(result.key?(:requestState))
    end

    test "the task is durably created before the CreateTaskResult is returned" do
      task_id = modern_request("tools/call", { name: "blocking_job", arguments: {} })[:result][:taskId]

      result = modern_request("tasks/get", { taskId: task_id })[:result]

      assert_equal("working", result[:status])
      assert_equal("complete", result[:resultType])
      [:result, :error, :inputRequests].each { |member| refute(result.key?(member)) }
    end

    test "a tool without task_support stays synchronous for an opted-in request" do
      result = modern_request("tools/call", { name: "greet", arguments: { name: "Ruby" } })[:result]

      assert_equal("complete", result[:resultType])
      assert_equal("Hello, Ruby!", result[:content][0][:text])
    end

    test "a legacy 2025-11-25 `task` param does not turn a synchronous tool into a task" do
      result = modern_request("tools/call", { name: "greet", arguments: {}, task: { ttl: 1000 } })[:result]

      assert_equal("complete", result[:resultType])
    end

    test "a completed task inlines the tool result and keeps the status message" do
      task_id = create_task("optional_job")

      task = wait_for_terminal(task_id)

      assert_equal("completed", task[:status])
      assert_equal("Running", task[:statusMessage])
      assert_equal([{ type: "text", text: "done in a task" }], task[:result][:content])
      refute(task.key?(:error))
    end

    test "a tool error completes the task with isError rather than failing it" do
      task = wait_for_terminal(create_task("tool_error_job"))

      assert_equal("completed", task[:status])
      assert(task[:result][:isError])
    end

    test "an exception fails the task with the internal error the synchronous call would answer" do
      reported = []
      @server.configuration.exception_reporter = ->(error, context) { reported << [error, context] }

      task = wait_for_terminal(create_task("raising_job"))

      assert_equal("failed", task[:status])
      assert_equal(JsonRpcHandler::ErrorCode::INTERNAL_ERROR, task[:error][:code])
      refute_match(/secret internals/, task.to_json)
      refute(task.key?(:result))
      assert(reported.any? { |error, _| error.message == "secret internals" })
    end

    test "a JSON-RPC error raised by the tool fails the task with that error" do
      task = wait_for_terminal(create_task("handler_error_job"))

      assert_equal({ code: -32603, message: "Rate limited", data: { retryAfter: 1 } }, task[:error])
      assert_equal("Rate limited", task[:statusMessage])
    end

    test "a required tool refuses a request that does not declare the extension" do
      error = modern_request("tools/call", { name: "required_job", arguments: {} }, capabilities: {})[:error]

      assert_equal(ErrorCodes::MISSING_REQUIRED_CLIENT_CAPABILITY, error[:code])
      assert_equal({ requiredCapabilities: { extensions: { "io.modelcontextprotocol/tasks" => {} } } }, error[:data])
    end

    test "tasks/* refuse a request that does not declare the extension, whatever the task id" do
      task_id = create_task("blocking_job")

      [
        ["tasks/get", { taskId: task_id }],
        ["tasks/update", { taskId: task_id, inputResponses: {} }],
        ["tasks/cancel", { taskId: task_id }],
        ["tasks/get", { taskId: "unknown" }],
      ].each do |method, params|
        error = modern_request(method, params, capabilities: {})[:error]

        assert_equal(ErrorCodes::MISSING_REQUIRED_CLIENT_CAPABILITY, error[:code], method)
      end
    end

    test "tasks/* on the legacy lifecycle are refused for lack of a per-request declaration" do
      error = @server.handle(legacy_request("tasks/get", { taskId: "x" }))[:error]

      assert_equal(ErrorCodes::MISSING_REQUIRED_CLIENT_CAPABILITY, error[:code])
    end

    test "tasks/* answer an unknown or malformed task id with invalid params" do
      ["tasks/get", "tasks/cancel"].each do |method|
        error = modern_request(method, { taskId: "nonexistent" })[:error]

        assert_equal(JsonRpcHandler::ErrorCode::INVALID_PARAMS, error[:code], method)
        assert_equal("Failed to retrieve task: Task not found", error[:message])
      end
      assert_equal(
        JsonRpcHandler::ErrorCode::INVALID_PARAMS,
        modern_request("tasks/update", { taskId: "nonexistent", inputResponses: {} })[:error][:code],
      )
      assert_equal(JsonRpcHandler::ErrorCode::INVALID_PARAMS, modern_request("tasks/get", { taskId: 42 })[:error][:code])
      assert_equal(JsonRpcHandler::ErrorCode::INVALID_PARAMS, modern_request("tasks/get", {})[:error][:code])
    end

    test "tasks/cancel acknowledges, settles a cooperative task to cancelled, and discards its late result" do
      task_id = create_task("blocking_job")

      ack = modern_request("tasks/cancel", { taskId: task_id })[:result]
      assert_equal({ resultType: "complete" }, ack)

      task = modern_request("tasks/get", { taskId: task_id })[:result]
      assert_equal("cancelled", task[:status])
      assert_equal("Cancelled by client", task[:statusMessage])

      @release << :go
      sleep(0.1)
      assert_equal("cancelled", modern_request("tasks/get", { taskId: task_id })[:result][:status])
    end

    test "an uncooperative task still ends cancelled, and its result never replaces that" do
      task_id = create_task("uncooperative_job")
      modern_request("tasks/cancel", { taskId: task_id })

      @release << :go
      sleep(0.1)

      task = modern_request("tasks/get", { taskId: task_id })[:result]
      assert_equal("cancelled", task[:status])
      refute(task.key?(:result))
    end

    test "tasks/cancel after completion is an idempotent acknowledgement that changes nothing" do
      task_id = create_task("optional_job")
      wait_for_terminal(task_id)

      ack = modern_request("tasks/cancel", { taskId: task_id })[:result]

      assert_equal({ resultType: "complete" }, ack)
      assert_equal("completed", modern_request("tasks/get", { taskId: task_id })[:result][:status])
    end

    test "an input_required result parks the task, and tasks/update resumes it once every request is answered" do
      task_id = create_task("ask_twice")

      task = wait_for_status(task_id, "input_required")
      assert_equal(["first", "second"], task[:inputRequests].keys)
      assert_equal("elicitation/create", task[:inputRequests]["first"][:method])
      refute(task.key?(:requestState))

      ack = modern_request("tasks/update", { taskId: task_id, inputResponses: { first: accepted("one") } })[:result]
      assert_equal({ resultType: "complete" }, ack)

      partial = modern_request("tasks/get", { taskId: task_id })[:result]
      assert_equal("input_required", partial[:status])
      assert_equal(["second"], partial[:inputRequests].keys)

      modern_request("tasks/update", { taskId: task_id, inputResponses: { second: accepted("two"), first: accepted("ignored") } })

      task = wait_for_terminal(task_id)
      assert_equal("completed", task[:status])
      assert_equal("one two round-1", task[:result][:content][0][:text])
    end

    test "tasks/update ignores keys that are not outstanding and still acknowledges" do
      task_id = create_task("ask_twice")
      wait_for_status(task_id, "input_required")

      ack = modern_request("tasks/update", { taskId: task_id, inputResponses: { "unknown-key" => { ignored: true } } })[:result]

      assert_equal({ resultType: "complete" }, ack)
      assert_equal(["first", "second"], modern_request("tasks/get", { taskId: task_id })[:result][:inputRequests].keys)
    end

    test "tasks/update requires an inputResponses object" do
      task_id = create_task("ask_twice")

      error = modern_request("tasks/update", { taskId: task_id })[:error]

      assert_equal(JsonRpcHandler::ErrorCode::INVALID_PARAMS, error[:code])
    end

    test "input requests the request's capabilities cannot fulfill fail the task with -32021" do
      task = wait_for_terminal(create_task("ask_sampling"))

      assert_equal("failed", task[:status])
      assert_equal(ErrorCodes::MISSING_REQUIRED_CLIENT_CAPABILITY, task[:error][:code])
      assert_equal({ requiredCapabilities: { sampling: {} } }, task[:error][:data])
    end

    test "a task past its TTL is no longer found" do
      server = Server.new(name: "ttl", tasks: Tasks::Manager.new(ttl_ms: 50, poll_interval_ms: 10))
      server.define_tool(name: "quick", task_support: :optional) { Tool::Response.new([{ type: "text", text: "ok" }]) }
      task_id = modern_request("tools/call", { name: "quick", arguments: {} }, server: server)[:result][:taskId]
      assert_equal(50, modern_request("tasks/get", { taskId: task_id }, server: server)[:result][:ttlMs])

      sleep(0.1)

      error = modern_request("tasks/get", { taskId: task_id }, server: server)[:error]
      assert_equal(JsonRpcHandler::ErrorCode::INVALID_PARAMS, error[:code])
    end

    test "a task created by one principal is invisible to another" do
      alice = Server::OAuth::AccessToken.new(token: "a", subject: "alice", issuer: "https://idp")
      bob = Server::OAuth::AccessToken.new(token: "b", subject: "bob", issuer: "https://idp")
      task_id = modern_request("tools/call", { name: "blocking_job", arguments: {} }, auth_info: alice)[:result][:taskId]

      assert_equal("working", modern_request("tasks/get", { taskId: task_id }, auth_info: alice)[:result][:status])
      ["tasks/get", "tasks/cancel"].each do |method|
        error = modern_request(method, { taskId: task_id }, auth_info: bob)[:error]

        assert_equal(JsonRpcHandler::ErrorCode::INVALID_PARAMS, error[:code], method)
      end
      assert_equal(JsonRpcHandler::ErrorCode::INVALID_PARAMS, modern_request("tasks/get", { taskId: task_id })[:error][:code])
    end

    test "run_task gathers input synchronously first, then continues as a task" do
      round1 = modern_request("tools/call", { name: "composed", arguments: {} })[:result]
      assert_equal("input_required", round1[:resultType])
      refute(round1.key?(:taskId))

      round2 = modern_request("tools/call", { name: "composed", arguments: {}, inputResponses: { name: accepted("Alice") } })[:result]
      assert_equal("task", round2[:resultType])
      refute(round2.key?(:requestState))

      task = wait_for_terminal(round2[:taskId])
      assert_equal("Hello, Alice (task)", task[:result][:content][0][:text])
    end

    test "run_task runs the work inline for a request that does not declare the extension" do
      result = modern_request(
        "tools/call",
        { name: "composed", arguments: {}, inputResponses: { name: accepted("Bob") } },
        capabilities: { elicitation: {} },
      )[:result]

      assert_equal("complete", result[:resultType])
      assert_equal("Hello, Bob (inline)", result[:content][0][:text])
    end

    test "run_task(required: true) refuses a request that does not declare the extension" do
      error = modern_request("tools/call", { name: "composed_required", arguments: {} }, capabilities: {})[:error]

      assert_equal(ErrorCodes::MISSING_REQUIRED_CLIENT_CAPABILITY, error[:code])
      assert_equal("task", modern_request("tools/call", { name: "composed_required", arguments: {} })[:result][:resultType])
    end

    test "tasks run through the configured executor" do
      jobs = []
      server = Server.new(name: "executor", tasks: Tasks::Manager.new(executor: ->(&work) { jobs << work }))
      server.define_tool(name: "job", task_support: :optional) { Tool::Response.new([{ type: "text", text: "ran" }]) }

      task_id = modern_request("tools/call", { name: "job", arguments: {} }, server: server)[:result][:taskId]
      assert_equal("working", modern_request("tasks/get", { taskId: task_id }, server: server)[:result][:status])

      jobs.each(&:call)
      assert_equal("completed", modern_request("tasks/get", { taskId: task_id }, server: server)[:result][:status])
    end

    test "an executor that cannot start the work fails the task" do
      server = Server.new(name: "executor", tasks: Tasks::Manager.new(executor: ->(&_work) { raise "pool full" }))
      server.configuration.exception_reporter = ->(*) {}
      server.define_tool(name: "job", task_support: :optional) { Tool::Response.new([]) }

      task_id = modern_request("tools/call", { name: "job", arguments: {} }, server: server)[:result][:taskId]

      assert_equal("failed", modern_request("tasks/get", { taskId: task_id }, server: server)[:result][:status])
    end

    test "tasks: accepts true for the defaults and refuses anything else" do
      assert_instance_of(Tasks::Manager, Server.new(tasks: true).tasks)
      assert_nil(Server.new.tasks)
      assert_raises(ArgumentError) { Server.new(tasks: :yes) }
    end

    test "task_support refuses unknown values and is not serialized into tools/list" do
      assert_raises(ArgumentError) { Tool.define(name: "bad", task_support: :sometimes) }
      assert_nil(Tool.define(name: "forbidden", task_support: :forbidden).task_support_value)

      tools = modern_request("tools/list", {})[:result][:tools]
      optional = tools.find { |tool| tool[:name] == "optional_job" }
      refute(optional.key?(:execution))
      refute(optional.key?(:taskSupport))
    end

    private

    def elicitation(message)
      { method: "elicitation/create", params: { message: message, requestedSchema: { type: "object", properties: { value: { type: "string" } } } } }
    end

    def accepted(value)
      { action: "accept", content: { value: value } }
    end

    def create_task(tool_name)
      result = modern_request("tools/call", { name: tool_name, arguments: {} })[:result]
      assert_equal("task", result[:resultType], result.inspect)
      result[:taskId]
    end

    def modern_request(method, params, capabilities: TASKS_CAPABILITIES, server: @server, auth_info: nil)
      meta = {
        "io.modelcontextprotocol/protocolVersion": PROTOCOL_VERSION,
        "io.modelcontextprotocol/clientCapabilities": capabilities,
      }
      server.handle({ jsonrpc: "2.0", id: next_id, method: method, params: params.merge(_meta: meta) }, auth_info: auth_info)
    end

    def legacy_request(method, params)
      { jsonrpc: "2.0", id: next_id, method: method, params: params }
    end

    def next_id
      @request_id += 1
    end

    def wait_for_status(task_id, status)
      wait_until(task_id) { |task| task[:status] == status }
    end

    def wait_for_terminal(task_id)
      wait_until(task_id) { |task| Tasks.terminal?(task[:status]) }
    end

    def wait_until(task_id)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      loop do
        task = modern_request("tasks/get", { taskId: task_id })[:result]
        return task if yield(task)

        flunk("task #{task_id} stayed #{task[:status]}") if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep(0.01)
      end
    end
  end
end
