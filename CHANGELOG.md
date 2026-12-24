# CHANGELOG

## 0.4.0 [2026-12-24]

- [Fix] Creating a schedule that exists returns `TemporalEx.Error.ScheduleAlreadyExists` with the schedule's ID. It returned `WorkflowAlreadyStarted`, without an ID. Code that matches that one for schedules has to change.
- [Fix] `WorkflowHandle.cancel/2` and `terminate/2` on a handle from `start_workflow/4` or `signal_with_start/6` reach the workflow's current run after it continued as new, was retried, ran again on its cron schedule or was reset. `cancel` answered `:ok` and did nothing, and `terminate` answered `WorkflowNotFound`. The handle now carries the ID of the workflow's first run, so a later workflow with the same ID is never touched: while one is running, `cancel` on the old handle answers `WorkflowNotFound` and no longer `:ok`. Older servers (seen on 1.25) do not return that ID when the call joined a running workflow, and such a handle still means one run.
- [Fix] A call whose connection is closed under it, by the server or by a proxy, is always sent again on a new connection, except for a `terminate` or `delete` (see 0.3.3). It usually came back as `RPCError{code: 13, message: "stream_error: :closed"}`, and was sent again only when two messages about the close happened to arrive in the other order.
- [Fix] `:ca_cert_file` turns TLS on. Without an `https://` target or a client certificate it was ignored, so the client connected in plain text and sent the `:api_key` readable. A client with certificates and an `http://` target no longer starts: with only a CA certificate it connected in plain text, and with a client certificate it failed on the first call.

## 0.3.3 [2026-12-24]

- [Fix] A retried RPC is no longer applied twice. When Temporal recycles a connection (about every five minutes) the reply to an RPC can be lost and the client sends it again: one `signal` was recorded twice, and `start_workflow` answered `WorkflowAlreadyStarted` for the workflow it had just started. Every request that has a `request_id` field now carries one, generated when none is given (`nil` and `""` count as none). `WorkflowHandle.reset/2` failed without one, so it works as documented now.
- [Fix] A `terminate` or `delete` that may have reached the server is not sent again, because Temporal has no `request_id` for them. The second copy answered "not found" after the first had succeeded, or ended a workflow that was started with the same ID in the meantime. The caller now gets the connection error. The same goes for any other request without a `request_id` that is sent with `TemporalEx.Client.rpc/4` and changes something, like a workflow update.
- [Fix] `:timeout` covers the whole call: the wait for a connection, the RPC and its retry. The retry used to get all of it again, so a call could take twice as long.
- [Fix] `WorkflowHandle.result/2` waits for as long as `:timeout` says. It used to give up after 20 seconds with `:no_close_event`. It also follows a workflow that continues as new, is retried or runs again on a cron schedule, as `:follow_runs` always documented, and accepts `timeout: :infinity`.
- [Fix] The default data converter decodes what other SDKs send for `None`/`nil` (`binary/null`) and for raw bytes (`binary/plain`). A workflow that returned either crashed `result/2` and `query/4`. Both now return the converter's `{:error, reason}` for a payload it cannot decode.
- [Fix] An unknown workflow or schedule whose ID contains the word "namespace" is `WorkflowNotFound` / `ScheduleNotFound`, not `NamespaceNotFound`.
- [Fix] A failed query is `QueryFailed`. It came back as `RPCError{code: :invalid_argument}`, and `QueryFailed` was used for a workflow that could not be queried at all.
- [Fix] A query refused by `:reject_condition` returns the new `TemporalEx.Error.QueryRejected` with the workflow's status, instead of `{:ok, nil}`.
- [Fix] `signal_with_start/6` no longer drops `:id_reuse_policy`, `:id_conflict_policy` and `:start_delay`.
- [Fix] The client's `:identity` is sent with every request. It was accepted and ignored.
- [Fix] A server that does not answer while connecting gives `{:error, _}` instead of making the caller exit, which it did with the default options. Each such attempt also left a socket and a process behind.
- [Fix] Long polls survive a connection recycle. They were cut off 15 seconds after it started.
- [Fix] Search attributes work with a custom data converter: they are always sent as JSON, the only encoding Temporal accepts for them.
- [Fix] `ScheduleHandle.pause/2` and `unpause/2` with a `nil` or empty `:note` do what they say. Temporal answered `:ok` and changed nothing.
- [Fix] `create_schedule/3` raises without `:action`, which is required. It created a schedule that never ran anything.
- [Fix] A client that fails to start because of a wrong `:ca_cert_file` no longer leaves the mTLS key in the temp directory, and the key is written only once its file is private. A key that Erlang cannot parse is no longer quoted in the error message, and the client's own crash report and `:sys.get_status/1` no longer show the API key.
- [Fix] A failure to connect no longer reaches callers with its message wrapped in a second pair of quotes, and a duration such as `1.9999999999` no longer becomes an invalid one.
- [Improvement] `WorkflowAlreadyStarted`, `WorkflowNotFound`, `ScheduleNotFound` and `NamespaceNotFound` fill in their ID fields, except for a duplicate `create_schedule/3`, and `RPCError` keeps the server's `details` for every status.
- [Improvement] Options given as `nil` count as not given in `TemporalEx.Client.start_link/1`.
- [Improvement] The README says which gun to use with grpc 1.1. The one it asks for loses the connection, with every request on it, when a request is answered after its caller timed out or died.
- [Fix] The `:connect_retry` option is gone, and ignored if given. A small value such as `1` stopped the client from reconnecting for about two minutes after a dropped connection.
- [Improvement] New `TemporalEx.Client.identity/1` and `TemporalEx.Converter.Payload.safe_decode/2`. `TemporalEx.Converter.Common.to_search_attributes` no longer takes a data converter.
- [Improvement] Removed `WorkflowHandle.reset/1` and `ScheduleHandle.update/1`, which could only raise, the empty `TemporalEx.Application` and the unused `mox` test dependency.
- [Improvement] Requires Elixir 1.18, as `googleapis`, a dependency of `grpc`, already did.

## 0.3.2 [2026-12-21]

- [Improvement] The `:tls` options `:client_cert_pem_b64` and `:client_key_pem_b64` now also accept plain PEM, so a cert-manager-renewed Kubernetes TLS Secret can feed them directly. Surrounding whitespace is trimmed, and a value that then starts with `-----BEGIN` is used as PEM; anything else is base64-decoded as before.
- [Improvement] Refreshed dependencies: `temporalio` 1.64.1 → 1.64.6, `grpc` 1.0.6 → 1.1.0, `gun` 2.4.1 → 2.7.0, `cowlib` 2.21.0 → 2.24.0, `telemetry` 1.4.2 → 1.4.3, plus dev tools (`ex_doc` 0.40.5, `dialyxir` 1.4.9).

## 0.3.1 [2026-11-14]

- [Fix] `:call_timeout` is now the default timeout of every RPC; a per-call `timeout:` still overrides it.
- [Fix] `start_workflow`, `signal_with_start`, `list_workflows`, `count_workflows`, `get_system_info`, `create_schedule` and `list_schedules` now honour a per-call `:timeout`.
- [Fix] Stopping or restarting a client (including through its supervisor) now closes its gRPC connection instead of leaking it.
- [Improvement] HTTP/2 keepalive pings every 30s close a connection whose peer stopped answering, so the client reconnects instead of timing out every RPC; override with `adapter_opts: [http2_opts: %{keepalive: ms}]`. RPCs still running on a connection that keepalive closes are retried once on a new one, so give long-timeout signals a `:request_id`.

## 0.3.0 [2026-11-06]

- [Improvement] Moved to `grpc` 1.0.6 (from 0.11.5) through `temporalio` 1.64.1, clearing CVE-2026-48853 (CRITICAL) and CVE-2026-48599 / CVE-2026-53430 / CVE-2026-48854 (HIGH). 1.0.6 is the minimum: it fixes the gun adapter wedging every RPC after a connection drop.
- [Improvement] `gun` is a direct dependency, since grpc 1.0 no longer brings an HTTP/2 transport on its own. grpc requires `gun ~> 2.4.0`, so it moves from 2.6.0 to 2.4.1.
- [Fix] Adapted `TemporalEx.Client` to grpc 1.0's connection model: grpc's application now starts `GRPC.Client.Supervisor`, and an RPC refused by a stopped connection process (`:noproc`, `:normal`, `:shutdown` or `{:shutdown, _}`) goes through the reconnect-and-retry-once path. No public API change.
- [Fix] grpc 1.0.6's pre-flight refusal of an RPC on a dead connection (`UNAVAILABLE "no healthy connection available…"`) is retried after a reconnect, so a Temporal connection recycle no longer reaches callers. Other `UNAVAILABLE` errors still surface, since the server may already have acted on them.

## 0.2.7 [2026-09-09]

- [Improvement] Refreshed dependencies. Direct: `temporalio` 1.62.7 → 1.62.13, `castore` 1.0.18 → 1.0.21, `jason` 1.4.4 → 1.4.5, plus the dev/test tools (`mox` 1.2.0 → 1.3.1, `ex_doc` 0.40.1 → 0.40.4, `credo` 1.7.17 → 1.7.19, `dialyxir` 1.4.7 → 1.4.8). Transitively this pulls the transport forward: `gun` 2.2.0 → 2.6.0, `cowlib` 2.16.0 → 2.20.0, `cowboy` 2.14.2 → 2.19.0 (clearing CVE-2026-43966, the HTTP request/response splitting issue fixed in cowboy 2.16.0), `mint` 1.7.1 → 1.10.0, `ranch` 2.2.0 → 2.3.0, `protobuf` 0.16.0 → 0.16.1, `telemetry` 1.4.1 → 1.4.2. No API or behavior change; the reconnect and GOAWAY-retry paths added in 0.2.2/0.2.4 still match on the same `gun` error strings under 2.6.0.
- [Note] `grpc` stays on 0.11.5 and still carries four open advisories (CVE-2026-48853 CRITICAL, CVE-2026-48599 / CVE-2026-53430 / CVE-2026-48854 HIGH). All four are fixed in `grpc` 1.0.0, which we cannot take yet: `temporalio` 1.62.13 itself requires `grpc ~> 0.11.0`. None of the four is reachable from this client — the RCE needs `GRPC.Codec.Erlpack` registered as a server codec, the authorization bypass needs HTTP transcoding, and the two exhaustion bugs are server request-body paths. This library is client-only and registers no custom codec, so the exposure is packaging, not runtime. Tracked separately for when `temporalio` unblocks the 1.0 line.

## 0.2.6 [2026-09-09]

- [New Feature] `TemporalEx.describe_task_queue/2,3` — calls `WorkflowService/DescribeTaskQueue` and decodes it to a plain map: `%{pollers: [%{identity, last_access_time, rate_per_second}], stats: %{backlog_count, backlog_age_ms, tasks_add_rate, tasks_dispatch_rate} | nil}`. A worker polls per task type, so the queue is described per type — `:workflow` (default), `:activity`, or `:nexus`; `report_stats` defaults on, and `backlog_age_ms` stays `nil` when unreported so an unknown age never reads as a real 0. An empty `pollers` list is the direct answer to "nothing is listening on this queue". `TemporalEx.Converter.TaskQueue` holds the request builder and response decoder.

## 0.2.5 [2026-09-07]

- [Fix] `TemporalEx.Client.Connection` temp PEM files now use a strongly-random name (`:crypto.strong_rand_bytes/1`) instead of `<os_pid>-<System.unique_integer/1>`. The 0.2.1 scheme is deterministic across BEAM *restarts* — a containerized BEAM keeps a stable OS pid and `unique_integer` resets from a low value on each boot — so a boot that wrote PEM files and crashed before cleanup (cleanup only runs on graceful shutdown) left names the next boot regenerated exactly. With a persisted `/tmp` (an emptyDir survives container restarts) every candidate then collides on `:eexist` and the client raises `could not allocate a unique temp PEM path after 8 attempts`, failing `TemporalEx.Client.init` and crash-looping the host application permanently. Random names are independent of pid, counter, and restart, so they never collide with leftover residue; the 8-attempt retry stays as defense-in-depth. Supersedes the 0.2.1 pid-suffix mitigation and covers both the multi-BEAM and the restart cases.

## 0.2.4 [2026-08-17]

- [Fix] `TemporalEx.Client` now reconnects and retries once when an RPC is refused by a connection the peer is draining — gun's `:stream_error: :closing` (the HTTP/2 GOAWAY a `keepAliveMaxConnectionAge` recycle sends) or a `{:goaway, …}` above `last_stream_id`. Both guarantee the server never processed the stream, so the retry can't double-execute; previously the recycle leaked to callers as `code: 13`. A server-sent RST (`:cancel`) or mid-flight `:closed` is left to surface, since the server may have processed the request first.

## 0.2.3 [2026-07-29]

- [Improvement] `namespace/1` and `data_converter/1` are served from `:persistent_term` instead of a `GenServer.call`. These immutable reads are now lock-free and no longer share the client mailbox, so a concurrent caller blocked mid-`connect` can't make them time out. Removes the `{:timeout, {GenServer, :call, [_, :get_namespace, 5000]}}` bursts seen on every facade op (describe/start/signal) during a Temporal blip.

## 0.2.2 [2026-07-28]

- [Fix] `TemporalEx.Client` no longer sticks on a dead gRPC channel after mid-RPC gun death (`:down: :normal` / `:down: :noproc` / connection errors): the channel is dropped and the **same** `rpc/4` reconnects and retries once, so a single transport blip is usually invisible to callers.
- [Improvement] RPC network I/O runs in the caller process, not inside the GenServer. Concurrent RPCs multiplex over one HTTP/2 connection; cheap `namespace/1` / `data_converter/1` reads no longer queue behind a long Temporal call.

## 0.2.1 [2026-05-21]

- [Fix] `TemporalEx.Client.Connection.write_temp_pem_file!/2` no longer crashes with `MatchError {:error, :eexist}` when two BEAMs on the same host both initialize a Temporal client. The temp filename now includes `:os.getpid()` so independent BEAMs don't share the `System.unique_integer/1` suffix space, and the allocator retries on collision up to 8 attempts before raising. Non-`:eexist` errors now surface a real message instead of a `MatchError`. Surfaced while iterating on pipex's cluster harness, which boots three sibling BEAMs alongside the test process.

## 0.2.0 [2026-04-13]

- [New Feature] Added `TemporalEx.create_schedule/3` for creating Temporal Schedules, returning a `TemporalEx.ScheduleHandle`. Supports interval, calendar, and cron specs; overlap / catchup / pause-on-failure policies; initial paused state; memos and search attributes.
- [New Feature] Added `TemporalEx.ScheduleHandle` struct for referencing an existing schedule.
- [New Feature] Added `TemporalEx.Converter.Schedule` to encode schedule options into the Temporal RPC request.
- [New Feature] Added schedule-related error variants to `TemporalEx.Error`.
- [Improvement] `TemporalEx.Error.from_rpc_error/2` now classifies `ALREADY_EXISTS` / `NOT_FOUND` status codes using structured gRPC error details (`WorkflowExecutionAlreadyStartedFailure`, `NamespaceNotFoundFailure`, `QueryFailedFailure`) plus a caller-supplied `:context` option (`:workflow` / `:schedule`) rather than substring-matching the error message. Previously a workflow whose id contained the word "schedule" (e.g. `daily-schedule-sync`) could be misclassified as a schedule error, breaking caller pattern matches.
- [Improvement] Refreshed dependencies.
- [Improvement] Expanded README with schedule usage examples.

## 0.1.0 [2026-03-02]

- [New Feature] Initial release of the Temporal client SDK for Elixir.
- [New Feature] `TemporalEx.Client` GenServer managing the gRPC connection and data converter.
- [New Feature] Workflow lifecycle API: `start_workflow/4`, `TemporalEx.WorkflowHandle.signal/4`, `TemporalEx.WorkflowHandle.terminate/2`, `TemporalEx.WorkflowHandle.result/1`.
- [New Feature] Workflow history retrieval via `TemporalEx.WorkflowHandle.get_history/2`.
- [New Feature] Payload / data converter layer (`TemporalEx.Converter.Payload`, `TemporalEx.Converter.Common`) with protobuf construction hidden from callers.
- [Fix] Ensured the workflow service stub module is loaded before checking exports.