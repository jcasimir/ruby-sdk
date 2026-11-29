# frozen_string_literal: true

require "test_helper"

module MCP
  class Server
    module Transports
      # The Tasks extension (SEP-2663) over stdio: a modern request creates a task whose work outlives the request,
      # and later requests on the same connection poll it.
      class StdioTasksTest < ActiveSupport::TestCase
        test "a task created over stdio is polled to completion on the same connection" do
          server = Server.new(name: "stdio_tasks", tasks: Tasks::Manager.new(poll_interval_ms: 10))
          server.define_tool(name: "job", task_support: :optional) { Tool::Response.new([{ type: "text", text: "done" }]) }
          transport = StdioTransport.new(server)
          reader, writer = IO.pipe
          output = StringIO.new
          original_stdin = $stdin
          original_stdout = $stdout

          begin
            $stdin = reader
            $stdout = output
            thread = Thread.new { transport.open }

            writer.puts(request(1, "tools/call", { name: "job", arguments: {} }))
            created = wait_for_response(output, 1)
            assert_equal("task", created.dig(:result, :resultType))
            task_id = created.dig(:result, :taskId)

            status = nil
            id = 2
            until status == "completed" || id > 200
              writer.puts(request(id, "tasks/get", { taskId: task_id }))
              status = wait_for_response(output, id).dig(:result, :status)
              id += 1
              sleep(0.01)
            end

            assert_equal("completed", status)
          ensure
            writer.close
            transport.close
            thread&.join(2)
            $stdin = original_stdin
            $stdout = original_stdout
          end
        end

        private

        def request(id, method, params)
          meta = {
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientCapabilities": { extensions: { "io.modelcontextprotocol/tasks" => {} } },
          }
          JSON.generate(jsonrpc: "2.0", id: id, method: method, params: params.merge(_meta: meta))
        end

        def wait_for_response(output, id)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
          loop do
            response = output.string.lines.map { |line| JSON.parse(line, symbolize_names: true) }.find { |message| message[:id] == id }
            return response if response

            flunk("no response to request #{id}") if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
            sleep(0.01)
          end
        end
      end
    end
  end
end
