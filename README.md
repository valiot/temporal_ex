# TemporalEx

Ergonomic [Temporal](https://temporal.io) client SDK for Elixir.

Provides a high-level API for interacting with Temporal workflow services. Work with plain Elixir terms — maps, keyword lists, strings — without constructing protobuf structs. Descriptions, histories and listings come back as Temporal's own protobuf structs.

## Installation

Add `temporal_ex` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:temporal_ex, "~> 0.4.0"}
  ]
end
```

With grpc 1.1, add this line to your application as well:

```elixir
{:gun, "~> 2.9", override: true}
```

grpc 1.1.0 asks for gun 2.7. With cowlib 2.22 or later, that version crashes when
the server answers a request whose caller has timed out or died, and every other
request on the connection fails with it
([elixir-grpc#660](https://github.com/elixir-grpc/grpc/issues/660)).

## Quick Start

```elixir
# Start a client (as part of your supervision tree)
{:ok, client} = TemporalEx.connect(
  target: "localhost:7233",
  namespace: "default"
)

# Start a workflow
{:ok, handle} = TemporalEx.start_workflow(client, "MyWorkflow", [%{key: "value"}],
  id: "my-workflow-123",
  task_queue: "my-task-queue"
)

# Interact with the workflow
:ok = TemporalEx.WorkflowHandle.signal(handle, "my-signal", [%{data: 1}])
{:ok, description} = TemporalEx.WorkflowHandle.describe(handle)
{:ok, [result]} = TemporalEx.WorkflowHandle.result(handle)
```

## Supervision Tree

For production use, start `TemporalEx.Client` under your application supervisor:

```elixir
children = [
  {TemporalEx.Client,
    name: :temporal_client,
    target: "localhost:7233",
    namespace: "default"
  }
]

Supervisor.start_link(children, strategy: :one_for_one)
```

Then reference the client by name:

```elixir
handle = TemporalEx.get_workflow_handle(:temporal_client, "my-workflow-123")
{:ok, desc} = TemporalEx.WorkflowHandle.describe(handle)
```

## Connection Options

| Option | Default | Description |
|--------|---------|-------------|
| `:target` | `"localhost:7233"` | Temporal server address as `host:port`; the port is required, and an `https://` prefix turns TLS on |
| `:namespace` | `"default"` | Default namespace |
| `:api_key` | `nil` | API key or Bearer token |
| `:tls` | `%{}` | TLS/mTLS config (see below) |
| `:name` | `nil` | GenServer registration name |
| `:call_timeout` | `5000` | Default timeout (ms) of every RPC; a per-call `timeout:` overrides it |
| `:adapter_opts` | `[]` | Extra gun adapter options, e.g. `http2_opts` (see keepalive below) |
| `:data_converter` | `TemporalEx.DataConverter.Json` | Custom data converter module |
| `:identity` | `"temporal_ex@<node>"` | Name the client signs its requests with, shown in workflow histories |

Every top-level function and handle operation also takes a per-call
`timeout:` (ms) that overrides `:call_timeout` for that RPC. In
`WorkflowHandle.result/2` it bounds the whole wait instead (default: 30000).

### Connection lifecycle and keepalive

Stopping the client (`GenServer.stop/1`, or its supervisor shutting it down or
restarting it) closes its gRPC connection. With grpc 1.1, RPCs still running on
it are cut off and their callers exit, although the server may have applied them.
With grpc 1.0 they get to finish.

The client sends an HTTP/2 PING every 30s and closes the connection when a ping
is still unanswered at the next one, so a connection whose peer went silent
(a half-open TCP flow after a NAT or load balancer dropped it) is replaced
within about a minute instead of failing every RPC with `DEADLINE_EXCEEDED`
until the OS gives up on the socket. A slow server is not affected: pings are
answered by the server's transport, independently of how long RPCs take.

30s is the interval Temporal's own SDKs use, and is above the 10s minimum a
Temporal frontend enforces by default (`frontend.keepAliveMinTime`; pinging
faster gets a GOAWAY `too_many_pings`). Pings are also sent while no RPC is in
flight, which the frontend allows by default
(`frontend.keepAlivePermitWithoutStream: true`). If your server sets
`keepAliveMinTime` above 30s, raise the interval above it:

```elixir
{TemporalEx.Client,
  target: "temporal.internal:7233",
  adapter_opts: [http2_opts: %{keepalive: 120_000}]}
```

If your server sets `keepAlivePermitWithoutStream: false`, no realistic interval
helps: it penalises any ping on an idle connection sent less than 2h after the
previous one, and answers a few with GOAWAY `too_many_pings`. Enable
permit-without-stream on the server, or turn keepalive off with
`http2_opts: %{keepalive: :infinity}` (losing silent-peer detection).

`keepalive` is gun's ping interval (ms) and `keepalive_tolerance` (default `1`)
the number of unanswered pings after which gun closes the connection.

### Retries

The client sends an RPC again, once, on a new connection and within the same
timeout, when:

- it was never sent, because the connection was gone or closing. Temporal
  recycles every connection about every five minutes, so this is routine
- the connection died before the reply, because the server or a proxy closed it,
  keepalive gave up on it or a recycle lost the reply, and a second copy does no
  harm: the RPC only reads, or carries a `request_id`

Every request that starts, signals, cancels or resets a workflow, or changes a
schedule, carries a `request_id`, by which Temporal recognises the second copy.
It is generated unless you pass `:request_id`. Pass your own when *you* may repeat
the call. The run that received a request is what remembers its ID, so a signal
without a run ID can still arrive twice if the workflow continued as new in
between.

`terminate` and `delete` have no `request_id` in Temporal's API. When the
connection dies under one of them the call returns a
`%TemporalEx.Error.RPCError{}`, and it may or may not have taken effect.

### TLS / mTLS

For Temporal Cloud:

```elixir
{TemporalEx.Client,
  target: "my-ns.tmprl.cloud:7233",
  namespace: "my-ns",
  api_key: "my-api-key",
  tls: %{
    client_cert_pem_b64: System.get_env("TEMPORAL_CLIENT_CERT"),
    client_key_pem_b64: System.get_env("TEMPORAL_CLIENT_KEY"),
    ca_cert_file: "/path/to/ca.pem"  # optional
  }
}
```

`client_cert_pem_b64` and `client_key_pem_b64` accept either plain PEM (for
example a Kubernetes TLS Secret's `tls.crt`/`tls.key`) or base64-encoded PEM.

Temporal Cloud domains (`.tmprl.cloud`, `.api.temporal.io`) automatically use HTTPS.
For any other server, TLS is on when the target starts with `https://`, or when
`:tls` has a CA certificate or a client certificate and key:

```elixir
{TemporalEx.Client,
  target: "temporal.internal:7233",
  tls: %{ca_cert_file: "/path/to/ca.pem"}
}
```

Without TLS everything is sent in clear text, the `:api_key` included. An
`http://` target means that, so a client that also has certificates does not start.

## API

### Workflow Operations

```elixir
# Start a workflow
{:ok, handle} = TemporalEx.start_workflow(client, "WorkflowType", args, opts)

# Start with an initial signal (atomic)
{:ok, handle} = TemporalEx.signal_with_start(client, "WorkflowType", args, "signal", signal_args, opts)

# Get a handle to an existing workflow
handle = TemporalEx.get_workflow_handle(client, "workflow-id")
handle = TemporalEx.get_workflow_handle(client, "workflow-id", "run-id")
```

### WorkflowHandle Operations

```elixir
{:ok, description} = TemporalEx.WorkflowHandle.describe(handle)
:ok              = TemporalEx.WorkflowHandle.signal(handle, "signal-name", [args])
{:ok, [answer]}  = TemporalEx.WorkflowHandle.query(handle, "query-type", [args])
:ok              = TemporalEx.WorkflowHandle.cancel(handle)
:ok              = TemporalEx.WorkflowHandle.terminate(handle, reason: "reason")
:ok              = TemporalEx.WorkflowHandle.delete(handle)
{:ok, page}      = TemporalEx.WorkflowHandle.get_history(handle)
{:ok, [result]}  = TemporalEx.WorkflowHandle.result(handle)
{:ok, run_id}    = TemporalEx.WorkflowHandle.reset(handle, workflow_task_finish_event_id: 4)
```

`query` and `result` return a list, because a workflow can answer with several
payloads. One that returns nothing gives `{:ok, []}` from `result`, or
`{:ok, [nil]}` if its SDK sends an explicit null, as Python's does for `None`.

A workflow that continues as new goes on in a new run. `cancel`, `terminate` and
`result` on the handle from `start_workflow` or `signal_with_start` follow it
there; `signal`, `query` and `describe` stay with the run in the handle. To reach
whichever run is current with those, get a handle without a run ID. Do the same to
cancel or terminate a workflow that `signal_with_start` found running, if your
Temporal is older than 1.32: that handle means one run.

### Schedule Operations

Temporal Schedules are server-side crons — Temporal starts workflow executions on the configured interval. The worker doesn't need to be running when the schedule is created; it just needs to be available to pick up workflow tasks from the queue.

```elixir
# Create a schedule that runs every 60 seconds
{:ok, handle} = TemporalEx.create_schedule(client, "my-schedule",
  spec: [intervals: [[every: 60]]],
  action: [
    workflow_type: "MyWorkflow",
    workflow_id: "my-workflow",
    task_queue: "my-queue",
    args: [%{key: "value"}]
  ],
  policies: [overlap_policy: :skip]
)

# Get a handle to an existing schedule
handle = TemporalEx.get_schedule_handle(client, "my-schedule")

# List all schedules
{:ok, schedules, next_token} = TemporalEx.list_schedules(client)
```

### ScheduleHandle Operations

```elixir
{:ok, description} = TemporalEx.ScheduleHandle.describe(handle)
:ok              = TemporalEx.ScheduleHandle.pause(handle, note: "maintenance")
:ok              = TemporalEx.ScheduleHandle.unpause(handle, note: "back online")
:ok              = TemporalEx.ScheduleHandle.trigger(handle)
:ok              = TemporalEx.ScheduleHandle.update(handle, schedule: [...])
:ok              = TemporalEx.ScheduleHandle.patch(handle, backfill: [[start_time: from, end_time: to]])
:ok              = TemporalEx.ScheduleHandle.delete(handle)
```

`update` replaces the whole definition: a paused schedule updated without
`state: [paused: true]` starts running again.

#### Schedule Spec Options

```elixir
# Interval-based (every N seconds, with optional offset)
spec: [intervals: [[every: 60], [every: 300, offset: 10]]]

# Calendar-based
spec: [calendars: [[hour: "8", minute: "30", day_of_week: "MON-FRI"]]]

# Cron expressions
spec: [cron_expressions: ["0 */5 * * *"]]

# With timezone and jitter
spec: [intervals: [[every: 60]], timezone: "America/Chicago", jitter: 5]
```

#### Overlap Policies

| Policy | Description |
|--------|-------------|
| `:skip` | Skip if previous is still running |
| `:buffer_one` | Buffer one execution |
| `:buffer_all` | Buffer all executions |
| `:cancel_other` | Cancel the running execution |
| `:terminate_other` | Terminate the running execution |
| `:allow_all` | Allow concurrent executions |

### Visibility

```elixir
{:ok, workflows, next_token} = TemporalEx.list_workflows(client, "WorkflowType = 'MyWorkflow'")
{:ok, count} = TemporalEx.count_workflows(client, "WorkflowType = 'MyWorkflow'")
```

### System

```elixir
{:ok, info} = TemporalEx.get_system_info(client)

# Who is polling a task queue, and how much is waiting in it
{:ok, %{pollers: pollers, stats: stats}} = TemporalEx.describe_task_queue(client, "my-queue")
{:ok, %{pollers: pollers}} = TemporalEx.describe_task_queue(client, "my-queue", type: :activity)
```

## Error Handling

Errors from Temporal are returned as typed structs:

- `TemporalEx.Error.WorkflowAlreadyStarted`
- `TemporalEx.Error.WorkflowNotFound` (also for a signal or a termination of a closed workflow)
- `TemporalEx.Error.ScheduleAlreadyExists`
- `TemporalEx.Error.ScheduleNotFound`
- `TemporalEx.Error.NamespaceNotFound`
- `TemporalEx.Error.QueryFailed`
- `TemporalEx.Error.QueryRejected`
- `TemporalEx.Error.RPCError` (catch-all, also for a failure to connect)

```elixir
case TemporalEx.start_workflow(client, "MyWorkflow", [], id: "wf-1", task_queue: "q") do
  {:ok, handle} -> {:ok, handle.run_id}
  {:error, %TemporalEx.Error.WorkflowAlreadyStarted{run_id: run_id}} -> {:ok, run_id}
  {:error, %TemporalEx.Error.RPCError{message: message}} -> {:error, message}
end
```

`WorkflowHandle.result/2` also returns how a workflow ended, e.g.
`{:error, {:workflow_failed, failure}}` or `{:error, :workflow_terminated}`. Its
docs list them all.

A call exits, like any `GenServer.call/2`, when the client is not running.

## Custom Data Converter

Implement the `TemporalEx.DataConverter` behaviour to use a custom serialization format:

```elixir
defmodule MyConverter do
  @behaviour TemporalEx.DataConverter

  @impl true
  def encoding, do: "my-encoding"

  # The encoding has to be in the metadata: workers choose how to decode by it.
  @impl true
  def encode(term), do: {:ok, {serialize(term), %{"encoding" => encoding()}}}

  @impl true
  def decode(binary, _metadata), do: {:ok, deserialize(binary)}
end

{TemporalEx.Client, data_converter: MyConverter, ...}
```

Search attributes do not go through the converter: Temporal has to read them, so
they are always JSON.

## Development

```sh
mise install
mise exec -- mix deps.get
mise exec -- temporal server start-dev --headless  # in another terminal
mise exec -- mix test
```

Most of the API is tested against that server, which has to be Temporal 1.32 or
later. Without one on `localhost:7233` those tests are skipped, not failed.

## License

MIT - see [LICENSE](LICENSE).
