---
layout: default
title: Tasks
nav_order: 5
---

# Tasks

Tasks (SEP-2663) is an extension (negotiated via [Capability Extensions](/extensions/capability-extensions/), identifier
`io.modelcontextprotocol/tasks`) that lets a server answer a `tools/call` with a task handle instead of the final result.
The work goes on in the background; the client polls `tasks/get` until the task reaches a terminal status, answers any
input the task asks for through `tasks/update`, and can cancel it with `tasks/cancel`. See the
[Tasks specification](https://github.com/modelcontextprotocol/ext-tasks/blob/main/specification/2026-07-28/tasks.md).

{: .important }
> The extension replaces the `tasks` utility of the 2025-11-25 specification, which this SDK does not implement: there is
> no `tasks/list` or `tasks/result`, the client sends no `task` hint on the request, and durations are `ttlMs` and
> `pollIntervalMs`. Tasks are only created for requests on the [modern lifecycle](/server/discover/), since only those carry
> per-request client capabilities.

## Serving Tasks

Pass a `MCP::Tasks::Manager` as `tasks:` and mark the tools that may run as tasks with `task_support`:

```ruby
server = MCP::Server.new(
  name: "reports",
  tasks: MCP::Tasks::Manager.new(
    store: MCP::Tasks::InMemoryStore.new, # the default
    ttl_ms: 60 * 60 * 1000,               # how long a task is kept after creation; nil for unlimited
    poll_interval_ms: 2_000,              # the polling interval suggested to clients
  ),
)

server.define_tool(name: "render_report", task_support: :optional) do |month:, server_context:|
  server_context.task&.update_status("Rendering #{month}")
  MCP::Tool::Response.new([{ type: "text", text: Reports.render(month) }])
end
```

Configuring `tasks:` (or `tasks: true` for the defaults) advertises `io.modelcontextprotocol/tasks` under
`capabilities.extensions` and serves `tasks/get`, `tasks/update`, and `tasks/cancel`.
Class-based tools declare the setting with `task_support :optional` in the class body.

`task_support` decides what happens to a call:

| Value | Request declares the extension | Request does not declare it |
|---|---|---|
| unset or `:forbidden` | runs synchronously | runs synchronously |
| `:optional` | runs as a task | runs synchronously |
| `:required` | runs as a task | refused with `-32021` |

{: .important }
> A server MUST NOT return a task to a request that does not declare the extension in its own
> `_meta["io.modelcontextprotocol/clientCapabilities"]`, whatever the client declared earlier. A client that does not opt in
> therefore sees no change at all, and a legacy `initialize` session never receives a task.

The `-32021` error for a `:required` tool names the missing capability in
`data.requiredCapabilities` (`{ extensions: { "io.modelcontextprotocol/tasks" => {} } }`).
The setting is server-side only: the extension defines no tool member for it, so it does not appear in `tools/list`.

### What the Client Sees

A task-backed call answers with a `CreateTaskResult`:

```json
{
  "resultType": "task",
  "taskId": "786512e2-9e0d-44bd-8f29-789f320fe840",
  "status": "working",
  "createdAt": "2026-07-28T10:30:00.000Z",
  "lastUpdatedAt": "2026-07-28T10:30:00.000Z",
  "ttlMs": 3600000,
  "pollIntervalMs": 2000
}
```

The task is in the store before that response is sent, so a `tasks/get` right after it always finds the task.
`tasks/get` then reports the status, with the tool's result inlined as `result` once the task is `completed`:

- A tool result with `isError: true` still ends `completed`: `failed` is reserved for JSON-RPC errors.
- An exception raised by the tool ends the task `failed`, with the same JSON-RPC error a synchronous call would have
  answered with (`-32603` without the exception's message, which goes to the exception reporter instead), or the error of
  a `MCP::Server::RequestHandlerError` raised on purpose.

### Inside a Task

The handler runs on another thread after the request has been answered. `server_context.task` is a `MCP::Tasks::TaskContext`
(nil outside a task) with `task_id`, `update_status(message)` to set the `statusMessage` the client sees, and `cancelled?`.

Because the request is over, the handler has no session: progress and log notifications are dropped (the specification
does not support them on tasks), and nested server-to-client requests are not available.

### Asking for Input

A handler asks for client input the same way it does on a synchronous call: it returns an
`MCP::Server::InputRequiredResult` (see [Multi Round-Trip Requests](/server/mrtr/)). In a task, the server parks the task in
`input_required` with those `inputRequests`, and the client answers through `tasks/update`. Once every outstanding request is
answered, the handler runs again with `server_context.input_responses` holding every answer received so far and
`server_context.request_state` holding the `request_state` of the result:

```ruby
server.define_tool(name: "delete_files", task_support: :optional) do |pattern:, server_context:|
  confirmation = server_context.input_response("confirm")
  unless confirmation
    next MCP::Server::InputRequiredResult.new(
      input_requests: {
        confirm: {
          method: "elicitation/create",
          params: {
            message: "Delete every file matching #{pattern}?",
            requestedSchema: { type: "object", properties: { confirm: { type: "boolean" } } },
          },
        },
      },
    )
  end

  deleted = confirmation.dig(:content, :confirm) ? Files.delete(pattern) : 0
  MCP::Tool::Response.new([{ type: "text", text: "Deleted #{deleted} files" }])
end
```

The same handler works synchronously for a client that did not opt in. Input requests the request's declared capabilities
cannot fulfill fail the task with `-32021`, as they would refuse a synchronous call. `tasks/update` accepts any subset of
the outstanding keys and ignores keys that are not outstanding. A key must not be reused over the task's lifetime, which the
specification requires: a handler that asks again for a key it was already answered fails the task.

### Deciding per Request

`task_support` decides before the handler runs. A handler that wants to decide itself, for example after gathering input
synchronously, calls `server_context.run_task` and returns what it returns:

```ruby
server.define_tool(name: "migrate") do |server_context:|
  target = server_context.input_response("target")
  next MCP::Server::InputRequiredResult.new(input_requests: { target: target_question }) unless target

  server_context.run_task do |task_server_context|
    task_server_context.task&.update_status("Migrating")
    MCP::Tool::Response.new([{ type: "text", text: Migration.run(target.dig(:content, :name)) }])
  end
end
```

When the request declares the extension, the block runs in a task and the call answers with its `CreateTaskResult`; otherwise
the block runs right away and its result is the answer. `run_task(required: true)` refuses a request that does not declare
the extension with `-32021` instead.

### Cancellation

`tasks/cancel` always acknowledges with an empty result. A task that is not terminal yet moves to `cancelled` at once, and
`server_context.cancelled?` turns true so the handler can stop (`server_context.raise_if_cancelled!` stops it there);
whatever the handler returns afterwards is discarded. Cancelling a task that already finished changes nothing.

### Expiry

A task is kept for `ttl_ms` from its creation. Once that has passed, the store deletes it the next time it is read and
`tasks/get` answers `-32602` (Task not found), which the specification allows.

### Who Can See a Task

When requests are bearer-authenticated (see [Authorization](/server/authorization/)), a task is bound to the principal that
created it (the token's issuer and subject, or client id), and `tasks/*` from anyone else are answered as if the task did not
exist. A task created without authentication is reachable by its id alone; ids come from `SecureRandom.uuid`, so they cannot
be guessed.

### Running the Work

By default each task runs on a new `Thread`. Pass `executor:` to bound concurrency, for example with a thread pool from
the `concurrent-ruby` gem:

```ruby
pool = Concurrent::FixedThreadPool.new(5)
MCP::Tasks::Manager.new(executor: ->(&work) { pool.post(&work) })
```

The executor is called with a block and must run it without waiting for it.

## Task Stores

`MCP::Tasks::InMemoryStore` keeps tasks in the process. That suits stdio servers and single-process HTTP servers, stateful or
stateless, as long as every request reaches the same process. When `tasks/get` may reach another process than the one that
created the task, supply a store they all share by subclassing `MCP::Tasks::Store` and implementing four primitives:

```ruby
class RedisTaskStore < MCP::Tasks::Store
  def create(task)
    # Persist the task, and return it only once a `get` from any process would find it.
  end

  def get(task_id)
    # The stored MCP::Tasks::Task, or nil.
  end

  def update(task_id)
    # Atomically replace the task with `yield(task)` (nil leaves it as it is) and return the new task;
    # nil when there is no such task.
  end

  def delete(task_id)
  end
end
```

The lifecycle (`complete`, `fail`, `cancel`, `request_input`, `resolve_input`, TTL handling) is built on those primitives in
the base class, so every store enforces the same transitions. `MCP::Tasks::Task` is an immutable value; serialize its members
however suits the backend. Optionally override `wait_for_change(task_id, timeout)`, which a task parked on input calls between
reads (the default sleeps, so the store is polled).

{: .note }
> The work of a task runs in the process that created it. With a shared store, any process can answer `tasks/get`,
> `tasks/update`, and `tasks/cancel`; the working process sees an update or a cancellation the next time it reads the task,
> but `server_context.cancelled?` only turns true at once when the cancellation reaches the same process.

## Transports

Tasks work on every transport. Over Streamable HTTP, `tasks/get`, `tasks/update`, and `tasks/cancel` must carry
an `Mcp-Name` header equal to `params.taskId` (the specification's routing header); a missing or mismatched header is
refused with `-32020` like any other name-bearing request. `MCP::Client::HTTP` sets it.

### Status Notifications

On a Streamable HTTP transport that serves `subscriptions/listen` (see [Subscriptions](/server/subscriptions/)), a client can
ask for `notifications/tasks` by task id instead of polling:

```json
{ "method": "subscriptions/listen", "params": { "notifications": { "taskIds": ["786512e2-..."] } } }
```

The acknowledgement lists the ids the server agreed to, which are the tasks that exist and that the requester may see, and
every change to those tasks is then sent on the stream as the full `DetailedTask`, result included. Asking for task ids without
declaring the extension on the listen request is refused with `-32021`. Task notifications are never broadcast to sessions,
and stdio, which has no listen stream, sends none: clients there poll.

## Client Support

A client opts in by declaring the extension, which the modern lifecycle sends on every request:

```ruby
client = MCP::Client.new(transport: MCP::Client::HTTP.new(url: "https://example.com/mcp"))
client.connect(capabilities: { extensions: MCP::Tasks.capability })

response = client.call_tool(name: "render_report", arguments: { month: "2026-07" })
result = response["result"]

if MCP::Tasks.create_task_result?(result)
  task = client.await_task(result, timeout: 300)
  result = task["result"] if task["status"] == "completed"
end
```

- `await_task(task_or_id, timeout: nil)` polls `tasks/get` at the server's `pollIntervalMs` until the task is terminal and
  returns that final task. While the task is `input_required`, it answers each new `inputRequests` entry through the handler
  registered with `on_elicitation`, `on_sampling`, or `on_roots` (see [Multi Round-Trip Requests](/client/mrtr/)) and sends
  the answers with `tasks/update`; without a matching handler it raises `MCP::Client::InputRequiredError`. Past `timeout`
  it raises `MCP::Client::TaskTimeoutError`.
- `get_task(task_id)`, `update_task(task_id, input_responses:)`, and `cancel_task(task_id)` send one request each and return
  its result Hash.
