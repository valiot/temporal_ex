defmodule TemporalEx.Client do
  @moduledoc """
  GenServer that owns the gRPC channel to a Temporal server and provides
  generic RPC dispatch.

  Adding new RPCs never requires changes to this module — callers simply
  pass the stub function name and a pre-built protobuf request to `rpc/4`.

  ## Concurrency & resilience

  Network I/O runs in the **caller** process, not inside the GenServer.
  The GenServer only checks out / invalidates the shared gun channel so:

    * concurrent RPCs multiplex over one HTTP/2 connection (gun streams)
    * cheap metadata reads (`namespace/1`, `data_converter/1`, `identity/1`)
      are served from `:persistent_term` and never touch the GenServer
      mailbox, so they can't queue behind a long `StartWorkflowExecution`
      *or* a blocking (re)connect
    * when the connection dies under an RPC, or refuses it because the server
      is recycling the connection (the HTTP/2 GOAWAY of a periodic
      `keepAliveMaxConnectionAge`), the channel is dropped and the **same**
      `rpc/4` call reconnects and retries once — callers typically never see a
      one-shot transport blip

  A request whose connection died may already have been applied: a recycle can
  lose the reply to it. Temporal recognises a second copy by its `request_id`, so
  `rpc/4` puts one on every request that has that field. One that changes
  something and has no such field, like a terminate or a delete, is retried only
  if it was never sent.

  When the peer closes the TCP connection in the middle of an RPC, the caller
  usually gets `stream_error: :closed` (code 13). grpc can also report a dead
  connection, which is retried: it depends on which of gun's two messages about
  the close arrives first.
  """

  use GenServer

  alias TemporalEx.Client.Connection
  alias TemporalEx.Converter.Common
  alias TemporalEx.Deadline

  @default_server "localhost:7233"
  @default_call_timeout 5_000
  @default_namespace "default"
  # The longest a caller waits for the channel, however large its RPC timeout.
  @checkout_timeout 10_000

  @workflow_service_stub Temporal.Api.Workflowservice.V1.WorkflowService.Stub

  defguardp connection_stopped(reason)
            when reason in [:noproc, :normal, :shutdown] or
                   (is_tuple(reason) and tuple_size(reason) == 2 and elem(reason, 0) == :shutdown)

  # ── Public API ──────────────────────────────────────────────────────

  @doc """
  Starts a client process linked to the caller. It connects on the first RPC.

  ## Options

  An option given as `nil` counts as not given.

    * `:target` — Temporal server address as `host:port`; the port is required
      (default: `"localhost:7233"`). An `https://` prefix turns TLS on.
      Temporal Cloud addresses get it by themselves.
    * `:namespace` — Default namespace (default: `"default"`)
    * `:api_key` — API key or Bearer token for auth. Without TLS it is sent in
      clear text.
    * `:tls` — TLS/mTLS config map with keys `:client_cert_pem_b64`,
      `:client_key_pem_b64`, `:ca_cert_file`. The cert and key take plain
      PEM or base64-encoded PEM, and giving both turns TLS on. `:ca_cert_file`
      alone does not: it needs an `https://` target.
    * `:identity` — Name the client signs its requests with, shown in workflow
      histories (default: `"temporal_ex@<node>"`)
    * `:data_converter` — Module implementing `TemporalEx.DataConverter`
      (default: `TemporalEx.DataConverter.Json`)
    * `:name` — GenServer registration name
    * `:call_timeout` — Default timeout in ms for every RPC; a per-call
      `:timeout` overrides it (default: 5000)
    * `:adapter_opts` — Extra gRPC adapter options. HTTP/2 keepalive defaults
      to a PING every 30s, closing the connection when one goes unanswered;
      override with `adapter_opts: [http2_opts: %{keepalive: ms}]`

  Stopping the client (normally or through its supervisor) closes its
  connection.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    name = Keyword.get(opts, :name)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc """
  Sends an RPC to the Temporal WorkflowService.

  I/O runs in the calling process. On a transport-level channel death the
  client invalidates the channel, reconnects, and retries the RPC **once**,
  if a second copy of the request does no harm.

  `rpc_name` must be an atom matching a function on the WorkflowService stub
  (e.g., `:start_workflow_execution`).

  `request` is a pre-built protobuf request struct. An empty `identity` is
  filled with the client's, and an empty `request_id` with a generated one, so
  that Temporal recognises a retried request.

  ## Options

    * `:namespace` — Override the default namespace for this call
    * `:timeout` — Override the client's `:call_timeout` for this call, in ms
      or `:infinity`. It covers all of it: the wait for a connection, the RPC
      and its retry
  """
  @spec rpc(GenServer.server(), atom(), struct(), keyword()) ::
          {:ok, struct()} | {:error, term()}
  def rpc(client, rpc_name, request, opts \\ []) do
    meta = meta(client)
    namespace = Keyword.get(opts, :namespace) || meta.namespace
    deadline = Deadline.new(Keyword.get(opts, :timeout) || meta.call_timeout)

    do_rpc(client, rpc_name, sign(request, meta), namespace, deadline, _retried? = false)
  end

  @doc "Returns the client's configured namespace."
  @spec namespace(GenServer.server()) :: String.t()
  def namespace(client), do: meta(client).namespace

  @doc "Returns the client's configured data converter module."
  @spec data_converter(GenServer.server()) :: module()
  def data_converter(client), do: meta(client).data_converter

  @doc "Returns the identity the client signs its requests with."
  @spec identity(GenServer.server()) :: String.t()
  def identity(client), do: meta(client).identity

  # ── RPC (caller process) ────────────────────────────────────────────

  # Done here, once per call, so that a retry sends the same `request_id`.
  defp sign(request, meta) do
    request
    |> fill_blank(:identity, fn -> meta.identity end)
    |> fill_blank(:request_id, &Common.request_id/0)
  end

  defp fill_blank(request, field, value_fun) do
    case request do
      %{^field => blank} when blank in [nil, ""] -> Map.put(request, field, value_fun.())
      _ -> request
    end
  end

  defp do_rpc(client, rpc_name, request, namespace, deadline, retried?) do
    with {:ok, channel, metadata} <- checkout(client, namespace, deadline) do
      opts = [metadata: metadata, timeout: Deadline.remaining(deadline)]
      result = invoke_rpc(rpc_name, channel, request, opts)
      dead? = transport_dead_error?(result)

      # No-op if another caller already replaced this channel. The retry's
      # checkout is sent after this message, so it gets a new channel.
      if dead?, do: GenServer.cast(client, {:invalidate, channel})

      if dead? and not retried? and Deadline.remaining(deadline) != 0 and
           (never_sent?(result) or repeatable?(rpc_name, request)),
         do: do_rpc(client, rpc_name, request, namespace, deadline, true),
         else: result
    end
  end

  # The client connects while it handles this call, so a host that does not
  # answer can outlast the caller's timeout. Nothing has been sent by then, so
  # that is an ordinary connection error and not a reason to exit the caller.
  defp checkout(client, namespace, deadline) do
    timeout = checkout_timeout(Deadline.remaining(deadline))
    GenServer.call(client, {:checkout, namespace}, timeout)
  catch
    :exit, {:timeout, {GenServer, :call, _}} ->
      {:error, Connection.format_connect_error(:timeout)}
  end

  defp checkout_timeout(:infinity), do: @checkout_timeout
  defp checkout_timeout(timeout), do: min(timeout, @checkout_timeout)

  # ── GenServer Callbacks ─────────────────────────────────────────────

  @impl true
  def init(opts) do
    # grpc keeps the connection under its own supervisor, not linked to us, so
    # only terminate/2 can close it; trapping exits makes terminate/2 run when
    # a supervisor shuts the client down too.
    Process.flag(:trap_exit, true)

    server = Connection.normalize_server_address(Keyword.get(opts, :target) || @default_server)

    # Before the key files are written, because it raises on an invalid key and a
    # client that fails to start never removes them.
    authorization = Connection.authorization_from_api_key(Keyword.get(opts, :api_key))

    grpc_config =
      Keyword.get(opts, :tls)
      |> normalize_map()
      |> Map.put(:adapter_opts, Keyword.get(opts, :adapter_opts) || [])

    {connect_opts, temp_pem_files} = Connection.grpc_connect_opts(server, grpc_config)

    meta = %{
      namespace: Keyword.get(opts, :namespace) || @default_namespace,
      identity: Keyword.get(opts, :identity) || "temporal_ex@#{node()}",
      data_converter: Keyword.get(opts, :data_converter) || TemporalEx.DataConverter.Json,
      call_timeout: Keyword.get(opts, :call_timeout) || @default_call_timeout
    }

    # Cache the immutable metadata so `namespace/1` / `data_converter/1` read
    # it lock-free instead of round-tripping the (possibly connect-blocked)
    # GenServer.
    meta_ref = meta_ref(Keyword.get(opts, :name))
    :persistent_term.put(meta_key(meta_ref), meta)

    {:ok,
     %{
       channel: nil,
       server: server,
       meta: meta,
       meta_ref: meta_ref,
       connect_opts: connect_opts,
       # Optional test seam: `(server, connect_opts) -> {:ok, channel} | {:error, reason}`.
       # Production always uses GRPC.Stub.connect/2.
       connect_fun: Keyword.get(opts, :connect_fun, &GRPC.Stub.connect/2),
       authorization: authorization,
       temp_pem_files: temp_pem_files
     }}
  end

  @impl true
  def handle_call({:checkout, namespace}, _from, state) do
    case ensure_channel(state) do
      {:ok, state} ->
        metadata = Connection.request_metadata(namespace, state.authorization)
        {:reply, {:ok, state.channel, metadata}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:meta, _from, state) do
    {:reply, state.meta, state}
  end

  @impl true
  def handle_cast({:invalidate, channel}, state) do
    if same_channel?(state.channel, channel) do
      # Also when the connection is already dead: grpc would dial it again.
      disconnect_channel(channel)
      {:noreply, %{state | channel: nil}}
    else
      {:noreply, state}
    end
  end

  # Trapping exits turns a linked process's death into this message; stop with
  # its reason as an untrapped client would have, but through terminate/2. An
  # untrapped process ignores a :normal exit signal, so keep ignoring it.
  @impl true
  def handle_info({:EXIT, _pid, :normal}, state), do: {:noreply, state}
  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  # Defining handle_info/2 replaces GenServer's default one, which ignored stray
  # messages; a stray message must not crash the client.
  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.channel, do: disconnect_channel(state.channel)
    :persistent_term.erase(meta_key(state.meta_ref))
    Connection.cleanup_temp_pem_files(state.temp_pem_files)
  end

  # Crash reports and :sys.get_status/1 print the state. Keep the API key out.
  @impl true
  def format_status(status) do
    Map.replace_lazy(status, :state, fn state ->
      %{state | authorization: state.authorization && "[redacted]"}
    end)
  end

  # ── Private ─────────────────────────────────────────────────────────

  # Immutable metadata (namespace, identity, data_converter, call_timeout) lives
  # in :persistent_term so reads are lock-free and can't queue behind a blocking
  # connect. Clients registered under an atom key by that name (a watchdog restart
  # overwrites the same key, no leak); anonymous, :global and :via ones key by pid.
  # A client that is killed skips terminate/2 and leaves its entry behind: one
  # small map, stale until the name is used again.
  defp meta_key(ref), do: {__MODULE__, :meta, ref}

  defp meta_ref(name) when is_atom(name) and name != nil, do: name
  defp meta_ref(_other), do: self()

  defp meta(client), do: cached_meta(client) || GenServer.call(client, :meta)

  # A caller holding the pid of a client that is cached under its name resolves
  # pid -> name; anonymous clients hit their pid key directly. `Process.info/2`
  # reads the PCB without messaging the process, so it stays lock-free even while
  # the mailbox is pinned mid-connect.
  defp cached_meta(client) when is_atom(client), do: get_meta(client)
  defp cached_meta(client) when is_pid(client), do: get_meta(client) || meta_by_name(client)

  # `{:global, name}`, `{:via, module, name}` or `{name, node}`.
  defp cached_meta(client) do
    case GenServer.whereis(client) do
      pid when is_pid(pid) -> cached_meta(pid)
      _ -> nil
    end
  end

  defp meta_by_name(pid) when node(pid) == node() do
    case Process.info(pid, :registered_name) do
      {:registered_name, name} when is_atom(name) -> get_meta(name)
      _ -> nil
    end
  end

  # Process.info/2 raises on a remote pid, so a remote client falls back to the
  # GenServer instead of crashing the caller.
  defp meta_by_name(_pid), do: nil

  defp get_meta(ref), do: :persistent_term.get(meta_key(ref), nil)

  defp ensure_channel(%{channel: nil} = state) do
    case state.connect_fun.(state.server, state.connect_opts) do
      {:ok, channel} -> {:ok, %{state | channel: channel}}
      {:error, reason} -> {:error, Connection.format_connect_error(reason)}
    end
  end

  defp ensure_channel(state), do: {:ok, state}

  defp invoke_rpc(rpc_name, channel, request, opts) do
    Code.ensure_loaded(@workflow_service_stub)

    if function_exported?(@workflow_service_stub, rpc_name, 3) do
      apply(@workflow_service_stub, rpc_name, [channel, request, opts])
    else
      {:error, "Unknown Temporal RPC: #{rpc_name}"}
    end
  catch
    # grpc 1.0.x only: 1.1 turns this exit into a `connection_error` itself, and
    # here it takes the same form so that the retry path knows one spelling.
    #
    # grpc sends the request through a per-channel connection GenServer, and a
    # call to one that has stopped *exits*. Only reasons that mean the process
    # stopped are caught: `:noproc`, `:normal` (disconnect), `:shutdown` (its
    # supervisor) and `{:shutdown, _}` (gun died). It posts to gun and replies
    # inside the same `handle_call`, so such a request never reached gun. A
    # `:timeout` exit deliberately propagates — the server may already have
    # acted on the request. Matched on the adapter's `{:request, …}` call so an
    # unrelated GenServer exit inside the stub is not mistaken for a dead
    # connection.
    :exit, {reason, {GenServer, :call, [_conn_pid, {:request, _path, _headers, _body}, _timeout]}}
    when connection_stopped(reason) ->
      {:error,
       %GRPC.RPCError{
         status: GRPC.Status.unavailable(),
         message: "connection_error: #{inspect(reason)}"
       }}
  end

  # RPCs that change nothing. A poll that is lost leaves its task to a later one.
  @reads ~w(count_ describe_ get_ list_ poll_ query_ scan_)

  # Whether it does no harm that the server gets a request twice. A second
  # terminate or delete would answer "not found" although the first succeeded, or
  # end a workflow that was started with the same ID in the meantime.
  defp repeatable?(_rpc_name, %{request_id: _}), do: true

  defp repeatable?(rpc_name, _request),
    do: rpc_name |> Atom.to_string() |> String.starts_with?(@reads)

  # Whether a request that `transport_dead_error?/1` is about never reached the
  # server: refused, or sent to a connection process that no longer existed.
  defp never_sent?({:error, %{status: status, message: message}}) do
    refused_stream?(message) or preflight_refusal?(status, message) or
      String.starts_with?(message, "connection_error: :noproc")
  end

  # Whether an RPC result is a transport-layer failure the client should retry
  # once on a fresh channel (see `do_rpc/6`), as opposed to a real server-side
  # error the caller must handle. Matched by message, because the message is
  # what says what happened to the request:
  #
  #   * `connection_error: …` — the connection was gone before the request, or
  #     died under it. In the second case the server may have applied it.
  #   * `no healthy connection available …` with `UNAVAILABLE` — grpc refuses an RPC
  #     *before sending it* when the channel's connection process is gone (`GRPC.Stub`'s
  #     private `fallback_channel/1`). Routine during Temporal's ~5-minute
  #     `keepAliveMaxConnectionAge` recycle.
  #   * a *refused* stream — see `refused_stream?/1`.
  #
  # Not matched by status: an `UNAVAILABLE` carrying none of the messages above
  # is the server's own answer, so it stays caller-visible.
  # The cost is coupling to upstream wording.
  #
  # `@doc false`: exposed only so the classification is unit-testable.
  @doc false
  def transport_dead_error?({:error, %GRPC.RPCError{status: status, message: message}})
      when is_binary(message) do
    String.starts_with?(message, "connection_error:") or refused_stream?(message) or
      preflight_refusal?(status, message)
  end

  def transport_dead_error?(_), do: false

  defp preflight_refusal?(status, message) do
    status == GRPC.Status.unavailable() and
      String.starts_with?(message, "no healthy connection available")
  end

  # A `stream_error:` where gun refused the request *before the server could
  # act on it*, so retrying it on a fresh connection is guaranteed not to
  # double-execute:
  #
  #   * `:closing` — gun rejects the cast in its `closing` state (which it does
  #     only with `retry: 0`, see `Connection.grpc_connect_opts/2`), the state
  #     an HTTP/2 GOAWAY drives it into. This is the production case: a periodic
  #     `keepAliveMaxConnectionAge` recycle on the Temporal frontend (or an
  #     ingress in front of it) that otherwise leaks as `code: 13`.
  #   * `{:goaway, …}` — a stream id above the GOAWAY `last_stream_id`, which
  #     RFC 7540 guarantees the server did not process.
  #
  # Deliberately NOT matched: a server-sent RST (`{:stream_error, :cancel, …}`,
  # "Stream reset by server") or a mid-flight `:closed`. The server may have
  # processed the request before the reset — those keep surfacing as `code: 13`
  # for the caller to decide.
  defp refused_stream?(message) do
    String.starts_with?(message, "stream_error:") and
      (String.contains?(message, ":closing") or String.contains?(message, "{:goaway,"))
  end

  defp same_channel?(left, right) do
    case {channel_conn_pid(left), channel_conn_pid(right)} do
      {a, b} when is_pid(a) and is_pid(b) -> a == b
      _ -> false
    end
  end

  defp channel_conn_pid(%{adapter_payload: %{conn_pid: pid}}) when is_pid(pid), do: pid
  defp channel_conn_pid(_), do: nil

  defp disconnect_channel(channel) do
    _ = GRPC.Stub.disconnect(channel)
    :ok
  catch
    # Already dead / half-closed / unexpected adapter payload — ignore.
    _, _ -> :ok
  end

  defp normalize_map(map) when is_map(map), do: map
  defp normalize_map(list) when is_list(list), do: Map.new(list)
  defp normalize_map(_), do: %{}
end
