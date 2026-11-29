# frozen_string_literal: true

require "test_helper"
require "rack"

module MCP
  class Server
    module Transports
      # The Tasks extension (SEP-2663) over Streamable HTTP: task creation and polling on stateful and stateless
      # transports, `Mcp-Name` routing for `tasks/*`, and `notifications/tasks` on `subscriptions/listen` streams.
      class StreamableHTTPTasksTest < ActiveSupport::TestCase
        TASKS_CAPABILITIES = { extensions: { "io.modelcontextprotocol/tasks" => {} } }.freeze

        setup do
          @release = Queue.new
          release = @release
          @server = Server.new(name: "tasks_http", tasks: Tasks::Manager.new(poll_interval_ms: 10))
          @server.define_tool(name: "gated_job", task_support: :optional) do
            release.pop
            Tool::Response.new([{ type: "text", text: "done" }])
          end
          @transports = []
        end

        teardown do
          @release << :go
          @transports.each(&:close)
        end

        [false, true].each do |stateless|
          mode = stateless ? "stateless" : "stateful"

          test "a #{mode} transport creates a task and serves tasks/get for it on a later request" do
            transport = new_transport(stateless: stateless)

            status, created = post(transport, "tools/call", { name: "gated_job", arguments: {} }, name_header: "gated_job")
            assert_equal(200, status)
            assert_equal("task", created.dig("result", "resultType"))
            task_id = created.dig("result", "taskId")

            _, polled = post(transport, "tasks/get", { taskId: task_id }, name_header: task_id)
            assert_equal("working", polled.dig("result", "status"))

            @release << :go
            assert_equal("completed", wait_for_terminal(transport, task_id).dig("result", "status"))
          end
        end

        test "tasks/* require Mcp-Name to match the task id" do
          transport = new_transport
          _, created = post(transport, "tools/call", { name: "gated_job", arguments: {} }, name_header: "gated_job")
          task_id = created.dig("result", "taskId")

          status, missing = post(transport, "tasks/get", { taskId: task_id }, name_header: nil)
          assert_equal(400, status)
          assert_equal(ErrorCodes::HEADER_MISMATCH, missing.dig("error", "code"))

          status, mismatched = post(transport, "tasks/cancel", { taskId: task_id }, name_header: "another-task")
          assert_equal(400, status)
          assert_equal(ErrorCodes::HEADER_MISMATCH, mismatched.dig("error", "code"))
        end

        test "tasks/* without the extension declared answer -32021 with HTTP 400" do
          transport = new_transport

          status, body = post(transport, "tasks/get", { taskId: "x" }, name_header: "x", capabilities: {})

          assert_equal(400, status)
          assert_equal(ErrorCodes::MISSING_REQUIRED_CLIENT_CAPABILITY, body.dig("error", "code"))
        end

        test "subscriptions/listen acknowledges visible task ids and streams notifications/tasks for them only" do
          transport = new_transport
          _, created = post(transport, "tools/call", { name: "gated_job", arguments: {} }, name_header: "gated_job")
          task_id = created.dig("result", "taskId")

          io = open_listen(transport, notifications: { taskIds: [task_id, "unknown-task"] })
          ack = sse_events(io).first
          assert_equal({ "taskIds" => [task_id] }, ack.dig("params", "notifications"))

          @release << :go
          notification = wait_for_event(io) { |event| event["method"] == "notifications/tasks" && event.dig("params", "status") == "completed" }

          assert_equal(task_id, notification.dig("params", "taskId"))
          assert_equal([{ "type" => "text", "text" => "done" }], notification.dig("params", "result", "content"))
          assert_equal("listen-1", notification.dig("params", "_meta", "io.modelcontextprotocol/subscriptionId"))
          refute(notification["params"].key?("resultType"))
        end

        test "a listen stream that did not ask for a task hears nothing about it" do
          transport = new_transport
          io = open_listen(transport, notifications: { toolsListChanged: true })
          _, created = post(transport, "tools/call", { name: "gated_job", arguments: {} }, name_header: "gated_job")

          @release << :go
          wait_for_terminal(transport, created.dig("result", "taskId"))

          assert(sse_events(io).none? { |event| event["method"] == "notifications/tasks" })
        end

        test "subscriptions/listen for task ids without the extension declared is refused with -32021" do
          transport = new_transport

          response = transport.handle_request(rack_request("subscriptions/listen", listen_body({ taskIds: ["t"] }, capabilities: {})))

          assert_equal(400, response[0])
          assert_equal(ErrorCodes::MISSING_REQUIRED_CLIENT_CAPABILITY, JSON.parse(response[2].join).dig("error", "code"))
        end

        test "subscriptions/listen refuses taskIds that are not an array of strings" do
          transport = new_transport

          response = transport.handle_request(rack_request("subscriptions/listen", listen_body({ taskIds: "t" })))

          assert_equal(400, response[0])
          assert_equal(JsonRpcHandler::ErrorCode::INVALID_PARAMS, JSON.parse(response[2].join).dig("error", "code"))
        end

        private

        def new_transport(stateless: false)
          transport = StreamableHTTPTransport.new(@server, stateless: stateless, listen_keepalive_interval: nil)
          @server.transport = transport
          @transports << transport
          transport
        end

        def post(transport, method, params, name_header:, capabilities: TASKS_CAPABILITIES)
          body = {
            jsonrpc: "2.0",
            id: SecureRandom.uuid,
            method: method,
            params: params.merge(_meta: envelope(capabilities)),
          }.to_json
          response = transport.handle_request(rack_request(method, body, name_header: name_header))
          [response[0], JSON.parse(response[2].join)]
        end

        def rack_request(method, body, name_header: nil)
          env = {
            "REQUEST_METHOD" => "POST",
            "PATH_INFO" => "/",
            "HTTP_ACCEPT" => "application/json, text/event-stream",
            "CONTENT_TYPE" => "application/json",
            "HTTP_MCP_PROTOCOL_VERSION" => "2026-07-28",
            "HTTP_MCP_METHOD" => method,
            "rack.input" => StringIO.new(body),
          }
          env["HTTP_MCP_NAME"] = name_header if name_header
          Rack::Request.new(env)
        end

        def envelope(capabilities)
          {
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": capabilities,
          }
        end

        def listen_body(notifications, capabilities: TASKS_CAPABILITIES)
          {
            jsonrpc: "2.0",
            id: "listen-1",
            method: "subscriptions/listen",
            params: { notifications: notifications, _meta: envelope(capabilities) },
          }.to_json
        end

        def open_listen(transport, notifications:)
          response = transport.handle_request(rack_request("subscriptions/listen", listen_body(notifications)))
          assert_equal(200, response[0])

          io = StringIO.new
          response[2].call(io)
          io
        end

        def sse_events(io)
          io.string.scan(/^data: (.+)$/).map { |match| JSON.parse(match[0]) }
        end

        def wait_for_event(io)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
          loop do
            event = sse_events(io).find { |candidate| yield(candidate) }
            return event if event

            flunk("no matching event in #{io.string.inspect}") if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
            sleep(0.01)
          end
        end

        def wait_for_terminal(transport, task_id)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
          loop do
            _, body = post(transport, "tasks/get", { taskId: task_id }, name_header: task_id)
            return body if Tasks.terminal?(body.dig("result", "status"))

            flunk("task #{task_id} did not finish") if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
            sleep(0.01)
          end
        end
      end
    end
  end
end
