# frozen_string_literal: true

require_relative "tasks/task"
require_relative "tasks/store"
require_relative "tasks/in_memory_store"
require_relative "tasks/create_task_result"
require_relative "tasks/task_context"
require_relative "tasks/manager"

module MCP
  # The Tasks extension (SEP-2663, `io.modelcontextprotocol/tasks`, the 2026-07-28 extension specification):
  # a server answers a `tools/call` with a task handle (`CreateTaskResult`, `resultType: "task"`) instead of
  # the final result, runs the work in the background, and the client polls `tasks/get` until the task reaches
  # a terminal status, answering the task's `inputRequests` through `tasks/update` and cancelling it through
  # `tasks/cancel`.
  #
  # Task creation is server-directed, but only for a request whose own per-request client capabilities
  # (`_meta["io.modelcontextprotocol/clientCapabilities"]`, the SEP-2575 envelope) declare the extension: a server
  # MUST NOT return `CreateTaskResult` to any other request, regardless of prior declarations, so a client that does
  # not opt in sees no change at all.
  #
  # This is not the `tasks` utility of the 2025-11-25 core specification, which the extension replaces
  # (no `tasks/list`, no `tasks/result`, no `params.task` hint, `ttlMs`/`pollIntervalMs` in place of `ttl`/`pollInterval`).
  #
  # @example Serving a long-running tool as a task
  #   server = MCP::Server.new(
  #     name: "jobs",
  #     tasks: MCP::Tasks::Manager.new(store: MCP::Tasks::InMemoryStore.new),
  #   )
  #   server.define_tool(name: "render_report", task_support: :optional) do |server_context:|
  #     server_context.task&.update_status("Rendering")
  #     MCP::Tool::Response.new([{ type: "text", text: render_report }])
  #   end
  #
  # https://github.com/modelcontextprotocol/ext-tasks/blob/main/specification/2026-07-28/tasks.md
  module Tasks
    EXTENSION_ID = "io.modelcontextprotocol/tasks"

    # Task statuses. The last three are terminal: once reached, a task never changes status again.
    module Status
      WORKING = "working"
      INPUT_REQUIRED = "input_required"
      COMPLETED = "completed"
      FAILED = "failed"
      CANCELLED = "cancelled"

      ALL = [WORKING, INPUT_REQUIRED, COMPLETED, FAILED, CANCELLED].freeze
      TERMINAL = [COMPLETED, FAILED, CANCELLED].freeze
    end

    # The `resultType` discriminator of a `CreateTaskResult`, reserved for this extension.
    RESULT_TYPE = "task"

    # Values accepted by a tool's `task_support` setting:
    # - `:optional` runs the tool as a task when the request opts in to the extension, and synchronously otherwise.
    # - `:required` runs the tool as a task when the request opts in, and refuses it with `-32021`
    #   (Missing Required Client Capability) otherwise.
    # A tool without the setting (`nil`, or `:forbidden`) always runs synchronously.
    TASK_SUPPORT_VALUES = [:forbidden, :optional, :required].freeze

    class << self
      # The `capabilities.extensions` fragment declaring the extension. The extension defines no settings,
      # so the declaration is an empty object. A server configured with `tasks:` advertises it on its own; a client
      # passes it in `connect(capabilities: { extensions: MCP::Tasks.capability })`.
      def capability
        { EXTENSION_ID => {} }
      end

      # The `requiredCapabilities` of the `-32021` error the extension's MUSTs call for.
      def required_capabilities
        { extensions: capability }
      end

      # Whether `client_capabilities` (a request's declared capabilities, symbol or string keys) declare the extension.
      def client_supports?(client_capabilities)
        extensions = read_key(client_capabilities, :extensions)
        read_key(extensions, EXTENSION_ID).is_a?(Hash)
      end

      # Whether a result Hash (string or symbol keys) is a `CreateTaskResult`.
      def create_task_result?(result)
        read_key(result, :resultType) == RESULT_TYPE
      end

      # Whether a task status is terminal.
      def terminal?(status)
        Status::TERMINAL.include?(status)
      end

      private

      def read_key(hash, key)
        return unless hash.is_a?(Hash)

        value = hash[key.to_sym]
        value.nil? ? hash[key.to_s] : value
      end
    end
  end
end
