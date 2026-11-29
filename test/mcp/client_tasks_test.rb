# frozen_string_literal: true

require "test_helper"

module MCP
  class ClientTasksTest < ActiveSupport::TestCase
    # Hands requests to an in-process server the way the modern lifecycle sends them: every request carries
    # the SEP-2575 envelope with the client's capabilities.
    class InProcessTransport
      attr_reader :requests

      def initialize(server, capabilities:)
        @server = server
        @capabilities = capabilities
        @requests = []
      end

      def send_request(request:)
        @requests << request
        stamped = Client::ModernEnvelope.stamp(request, protocol_version: "2026-07-28", client_info: nil, capabilities: @capabilities)
        JSON.parse(JSON.generate(@server.handle(JSON.parse(JSON.generate(stamped), symbolize_names: true))))
      end
    end

    setup do
      @server = Server.new(name: "client_tasks", tasks: Tasks::Manager.new(poll_interval_ms: 10))
      @server.define_tool(name: "job", task_support: :optional) do |server_context:|
        answer = server_context.input_response("confirm")
        next Server::InputRequiredResult.new(input_requests: { confirm: ClientTasksTest::ELICITATION_REQUEST }) unless answer

        Tool::Response.new([{ type: "text", text: "confirmed: #{answer[:content][:ok]}" }])
      end
      @server.define_tool(name: "endless", task_support: :optional) do |server_context:|
        sleep(0.01) until server_context.cancelled?
        Tool::Response.new([])
      end
      capabilities = { elicitation: {}, extensions: Tasks.capability }
      @transport = InProcessTransport.new(@server, capabilities: capabilities)
      @client = Client.new(transport: @transport)
    end

    ELICITATION_REQUEST = {
      method: "elicitation/create",
      params: { message: "OK?", requestedSchema: { type: "object", properties: { ok: { type: "boolean" } } } },
    }.freeze

    test "await_task answers inputRequests through the registered handler and returns the final task" do
      @client.on_elicitation { |_params| { action: "accept", content: { ok: true } } }
      created = @client.call_tool(name: "job", arguments: {})["result"]
      assert(Tasks.create_task_result?(created))

      task = @client.await_task(created, timeout: 5)

      assert_equal("completed", task["status"])
      assert_equal("confirmed: true", task.dig("result", "content", 0, "text"))
      assert_equal(1, @transport.requests.count { |request| request[:method] == "tasks/update" }, "each key is answered once")
    end

    test "await_task raises InputRequiredError when no handler can answer, leaving the task for update_task" do
      task_id = @client.call_tool(name: "job", arguments: {}).dig("result", "taskId")

      error = assert_raises(Client::InputRequiredError) { @client.await_task(task_id, timeout: 5) }
      assert_equal(["confirm"], error.input_requests.keys)

      assert_equal({ "resultType" => "complete" }, @client.update_task(task_id, input_responses: { confirm: { action: "accept", content: { ok: false } } }))
      assert_equal("confirmed: false", @client.await_task(task_id, timeout: 5).dig("result", "content", 0, "text"))
    end

    test "cancel_task acknowledges and get_task reports the cancellation" do
      task_id = @client.call_tool(name: "endless", arguments: {}).dig("result", "taskId")

      assert_equal({ "resultType" => "complete" }, @client.cancel_task(task_id))
      assert_equal("cancelled", @client.get_task(task_id)["status"])
    end

    test "await_task gives up after its timeout" do
      task_id = @client.call_tool(name: "endless", arguments: {}).dig("result", "taskId")

      error = assert_raises(Client::TaskTimeoutError) { @client.await_task(task_id, timeout: 0.05) }
      assert_equal("working", error.task["status"])
    ensure
      @client.cancel_task(task_id) if task_id
    end

    test "get_task raises ServerError for an unknown task" do
      error = assert_raises(Client::ServerError) { @client.get_task("unknown") }

      assert_equal(JsonRpcHandler::ErrorCode::INVALID_PARAMS, error.code)
    end

    test "a client that does not declare the extension gets synchronous results" do
      client = Client.new(transport: InProcessTransport.new(@server, capabilities: { elicitation: {} }))
      client.on_elicitation { |_params| { action: "accept", content: { ok: true } } }

      result = client.call_tool(name: "job", arguments: {})["result"]

      refute(Tasks.create_task_result?(result))
      assert_equal("confirmed: true", result.dig("content", 0, "text"))
    end
  end
end
