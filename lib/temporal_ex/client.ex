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
    * cheap metadata reads (`namespace/1`, `data_converter/1`) are served
      from `:persistent_term` and never touch the GenServer mailbox, so they
      can't queue behind a long `StartWorkflowExecution` *or* a blocking
      (re)connect
    * when gun dies mid-RPC (`:down: :normal` / `:noproc`), or the server
      drains a live connection mid-RPC (`:stream_error: :closing` — the HTTP/2
      GOAWAY a periodic `keepAliveMaxConnectionAge` recycle sends), the channel
      is dropped and the **same** `rpc/4` call reconnects and retries once —
      callers typically never see a one-shot transport blip
  """

  use GenServer

  alias TemporalEx.Client.Connection

  @default_server "localhost:7233"
  @default_call_timeout 5_000
  @default_namespace "default"
  # Checkout only holds the GenServer for connect/bookkeeping; keep this
  # bounded so a hung connect can't pin the mailbox forever.
  @checkout_timeout 10_000

  @workflow_service_stub Temporal.Api.Workflowservice.V1.WorkflowService.Stub

  defguardp connection_stopped(reason)
            when reason in [:noproc, :normal, :shutdown] or
                   (is_tuple(reason) and tuple_size(reason) == 2 and elem(reason, 0) == :shutdown)

  # ── Public API ──────────────────────────────────────────────────────

  @doc """
  Starts a client process linked to the caller.

  ## Options

    * `:target` — Temporal server address (default: `"localhost:7233"`)
    * `:namespace` — Default namespace (default: `"default"`)
    * `:api_key` — API key or Bearer token for auth
    * `:tls` — TLS/mTLS config map with keys `:client_cert_pem_b64`,
      `:client_key_pem_b64`, `:ca_cert_file`. The cert and key take plain
      PEM or base64-encoded PEM.
    * `:identity` — Client identity string
    * `:data_converter` — Module implementing `TemporalEx.DataConverter`
      (default: `TemporalEx.DataConverter.Json`)
    * `:name` — GenServer registration name
    * `:call_timeout` — Default timeout in ms for every RPC; a per-call
      `:timeout` overrides it (default: 5000)
    * `:connect_retry` — Number of gRPC connection retries (default: 0)
    * `:adapter_opts` — Extra gRPC adapter options. HTTP/2 keepalive defaults
      to a PING every 30s, closing the connection when one goes unanswered;
      override with `adapter_opts: [http2_opts: %{keepalive: ms}]`

  Stopping the client (normally or through its supervisor) closes its
  connection.
  """
  def start_link(opts \\ []) when is_list(opts) do
    name = Keyword.get(opts, :name)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc """
  Sends an RPC to the Temporal WorkflowService.

  I/O runs in the calling process. On a transport-level channel death the
  client invalidates the channel, reconnects, and retries the RPC **once**.

  `rpc_name` must be an atom matching a function on the WorkflowService stub
  (e.g., `:start_workflow_execution`).

  `request` is a pre-built protobuf request struct.

  ## Options

    * `:namespace` — Override the default namespace for this call
    * `:timeout` — Override the client's `:call_timeout` for this call
  """
  @spec rpc(GenServer.server(), atom(), struct(), keyword()) ::
          {:ok, struct()} | {:error, term()}
  def rpc(client, rpc_name, request, opts \\ []) do
    # A `timeout: nil` means "not given", so it falls back like a missing one.
    timeout = Keyword.get(opts, :timeout) || call_timeout(client)
    do_rpc(client, rpc_name, request, opts, timeout, _retried? = false)
  end

  @doc "Returns the client's configured namespace."
  @spec namespace(GenServer.server()) :: String.t()
  def namespace(client) do
    case fetch_meta(client) do
      {:ok, %{namespace: namespace}} -> namespace
      :error -> GenServer.call(client, :get_namespace)
    end
  end

  @doc "Returns the client's configured data converter module."
  @spec data_converter(GenServer.server()) :: module()
  def data_converter(client) do
    case fetch_meta(client) do
      {:ok, %{data_converter: data_converter}} -> data_converter
      :error -> GenServer.call(client, :get_data_converter)
    end
  end

  defp call_timeout(client) do
    case fetch_meta(client) do
      {:ok, %{call_timeout: call_timeout}} -> call_timeout
      :error -> GenServer.call(client, :get_call_timeout)
    end
  end

  # ── RPC (caller process) ────────────────────────────────────────────

  defp do_rpc(client, rpc_name, request, opts, timeout, retried?) do
    # Bound GenServer waits by the caller timeout so `timeout: 500` cannot
    # sit 10s on a hung connect. Cap at @checkout_timeout so a large RPC
    # timeout still can't pin the mailbox forever on connect.
    gs_timeout = genserver_timeout(timeout)

    case GenServer.call(client, {:checkout, opts}, gs_timeout) do
      {:ok, channel, call_opts} ->
        result = invoke_rpc(rpc_name, channel, request, put_timeout(call_opts, timeout))

        case transport_dead_error?(result) do
          true ->
            # Drop this channel (no-op if another caller already replaced it),
            # then retry the whole checkout+invoke once.
            _ = GenServer.call(client, {:invalidate, channel}, gs_timeout)

            case retried? do
              true -> result
              false -> do_rpc(client, rpc_name, request, opts, timeout, true)
            end

          false ->
            result
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # GenServer.call rejects 0; use 1ms as the floor for "already timed out".
  defp genserver_timeout(:infinity), do: @checkout_timeout

  defp genserver_timeout(timeout) when is_integer(timeout) and timeout > 0,
    do: min(timeout, @checkout_timeout)

  defp genserver_timeout(_), do: @checkout_timeout

  defp put_timeout(call_opts, timeout) when is_integer(timeout) and timeout > 0 do
    Keyword.put(call_opts, :timeout, timeout)
  end

  defp put_timeout(call_opts, _timeout), do: call_opts

  # ── GenServer Callbacks ─────────────────────────────────────────────

  @impl true
  def init(opts) do
    # grpc keeps the connection under its own supervisor, not linked to us, so
    # only terminate/2 can close it; trapping exits makes terminate/2 run when
    # a supervisor shuts the client down too.
    Process.flag(:trap_exit, true)

    server =
      (Keyword.get(opts, :target) || @default_server)
      |> Connection.normalize_server_address()

    namespace = Keyword.get(opts, :namespace, @default_namespace)
    api_key = Keyword.get(opts, :api_key)
    identity = Keyword.get(opts, :identity, "temporal_ex@#{node()}")
    data_converter = Keyword.get(opts, :data_converter, TemporalEx.DataConverter.Json)
    call_timeout = Keyword.get(opts, :call_timeout, @default_call_timeout)

    tls_config = Keyword.get(opts, :tls, %{}) |> normalize_map()

    grpc_config =
      tls_config
      |> Map.merge(%{
        connect_retry: Keyword.get(opts, :connect_retry, 0),
        adapter_opts: Keyword.get(opts, :adapter_opts, [])
      })

    {connect_opts, temp_pem_files} = Connection.grpc_connect_opts(server, grpc_config)

    # Optional test seam: `(server, connect_opts) -> {:ok, channel} | {:error, reason}`.
    # Production always uses GRPC.Stub.connect/2.
    connect_fun = Keyword.get(opts, :connect_fun, &GRPC.Stub.connect/2)

    # Cache the immutable metadata so `namespace/1` / `data_converter/1` read
    # it lock-free instead of round-tripping the (possibly connect-blocked)
    # GenServer. Keyed by registered name, or pid when anonymous.
    meta_ref = meta_ref(Keyword.get(opts, :name))

    if meta_ref,
      do:
        :persistent_term.put(meta_key(meta_ref), %{
          namespace: namespace,
          data_converter: data_converter,
          call_timeout: call_timeout
        })

    {:ok,
     %{
       channel: nil,
       server: server,
       namespace: namespace,
       connect_opts: connect_opts,
       connect_fun: connect_fun,
       authorization: Connection.authorization_from_api_key(api_key),
       identity: identity,
       data_converter: data_converter,
       call_timeout: call_timeout,
       temp_pem_files: temp_pem_files,
       meta_ref: meta_ref
     }}
  end

  @impl true
  def handle_call({:checkout, opts}, _from, state) do
    namespace = Keyword.get(opts, :namespace, state.namespace)

    case ensure_channel(state) do
      {:ok, connected_state} ->
        metadata = Connection.request_metadata(namespace, connected_state.authorization)
        call_opts = if map_size(metadata) > 0, do: [metadata: metadata], else: []
        {:reply, {:ok, connected_state.channel, call_opts}, connected_state}

      {:error, reason, disconnected_state} ->
        {:reply, {:error, reason}, disconnected_state}
    end
  end

  def handle_call({:invalidate, channel}, _from, state) do
    new_state =
      case same_channel?(state.channel, channel) do
        true ->
          # Best-effort close: :down corpses are already dead; half-open
          # connection_error blips would otherwise leak gun processes.
          disconnect_channel(channel)
          %{state | channel: nil}

        false ->
          state
      end

    {:reply, :ok, new_state}
  end

  def handle_call(:get_namespace, _from, state) do
    {:reply, state.namespace, state}
  end

  def handle_call(:get_data_converter, _from, state) do
    {:reply, state.data_converter, state}
  end

  def handle_call(:get_call_timeout, _from, state) do
    {:reply, state.call_timeout, state}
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
    case Map.get(state, :channel) do
      nil -> :ok
      channel -> disconnect_channel(channel)
    end

    case Map.get(state, :meta_ref) do
      nil -> :ok
      ref -> :persistent_term.erase(meta_key(ref))
    end

    Connection.cleanup_temp_pem_files(Map.get(state, :temp_pem_files, []))
    :ok
  end

  # ── Private ─────────────────────────────────────────────────────────

  # Immutable metadata (namespace, data_converter, call_timeout) lives in
  # :persistent_term so reads are lock-free and can't queue behind a blocking
  # connect. Named clients key by name (a watchdog restart overwrites the same
  # key, no leak); anonymous clients key by pid. via/global refs skip the cache
  # and fall back to the GenServer.
  defp meta_key(ref), do: {__MODULE__, :meta, ref}

  defp meta_ref(nil), do: self()
  defp meta_ref(name) when is_atom(name), do: name
  defp meta_ref(_other), do: nil

  # Named clients cache under the name only: a restart re-registers the same
  # name and overwrites the key, whereas a pid key would leak whenever
  # terminate/2 is skipped (a `:kill`). So a caller holding the pid of a
  # name-registered client resolves pid -> name first; anonymous clients hit
  # their pid key directly. `Process.info/2` reads the PCB without messaging the
  # process, so it stays lock-free even while the mailbox is pinned mid-connect.
  defp fetch_meta(client) when is_atom(client), do: get_meta(client)

  defp fetch_meta(client) when is_pid(client) do
    case get_meta(client) do
      {:ok, _} = found -> found
      :error -> fetch_meta_by_name(client)
    end
  end

  defp fetch_meta(_client), do: :error

  defp fetch_meta_by_name(pid) when node(pid) == node() do
    case Process.info(pid, :registered_name) do
      {:registered_name, name} when is_atom(name) -> get_meta(name)
      _ -> :error
    end
  end

  # Process.info/2 raises on a remote pid, so a remote client falls back to the
  # GenServer instead of crashing the caller.
  defp fetch_meta_by_name(_pid), do: :error

  defp get_meta(ref) do
    case :persistent_term.get(meta_key(ref), :undefined) do
      :undefined -> :error
      meta -> {:ok, meta}
    end
  end

  defp ensure_channel(%{channel: channel} = state) when not is_nil(channel) do
    {:ok, state}
  end

  defp ensure_channel(
         %{server: server, connect_opts: connect_opts, connect_fun: connect_fun} = state
       ) do
    case connect_fun.(server, connect_opts) do
      {:ok, channel} ->
        {:ok, %{state | channel: channel}}

      {:error, reason} ->
        {:error, Connection.format_connect_error(reason), %{state | channel: nil}}
    end
  end

  defp invoke_rpc(rpc_name, channel, request, opts) do
    Code.ensure_loaded(@workflow_service_stub)

    if function_exported?(@workflow_service_stub, rpc_name, 3) do
      case apply(@workflow_service_stub, rpc_name, [channel, request, opts]) do
        {:ok, response} -> {:ok, response}
        {:error, _} = error -> error
      end
    else
      {:error, "Unknown Temporal RPC: #{rpc_name}"}
    end
  catch
    # grpc >= 1.0 sends the request through a per-channel connection GenServer
    # instead of calling gun directly. When that process is already a corpse the
    # adapter's `GenServer.call` *exits* rather than returning an error tuple, so
    # the transport death would otherwise escape `transport_dead_error?/1` and
    # kill the caller. Re-shape it into the `:down:` form the retry path knows.
    #
    # Only reasons that mean the connection process stopped are re-shaped:
    # `:noproc`, `:normal` (disconnect), `:shutdown` (its supervisor) and
    # `{:shutdown, _}` (gun died). The process posts to gun and replies inside the
    # same `handle_call`, so a call that exits with one of these never reached
    # gun and a retry cannot double-execute. A `:timeout` exit deliberately
    # propagates — the server may already have acted on the request. Matched on
    # the adapter's `{:request, …}` call so an unrelated GenServer exit inside
    # the stub is not mistaken for a dead connection.
    :exit, {reason, {GenServer, :call, [_conn_pid, {:request, _path, _headers, _body}, _timeout]}}
    when connection_stopped(reason) ->
      {:error,
       %GRPC.RPCError{status: GRPC.Status.unavailable(), message: ":down: #{inspect(reason)}"}}
  end

  # Whether an RPC result is a transport-layer failure the client should retry
  # once on a fresh channel (see `do_rpc/6`), as opposed to a real server-side
  # error the caller must handle. Matched by message, because the message is
  # what says whether the request can have reached the server:
  #
  #   * `:down: …` / `connection_error` — gun died / couldn't reach the server.
  #   * `no healthy connection available …` with `UNAVAILABLE` — grpc >= 1.0.6 refuses an RPC
  #     *before sending it* when the channel's connection process is gone (`GRPC.Stub`'s
  #     private `fallback_channel/1`). Routine during Temporal's ~5-minute
  #     `keepAliveMaxConnectionAge` recycle.
  #   * a *refused* stream — see `refused_stream?/1`.
  #
  # Not matched by status: an `UNAVAILABLE` carrying none of the messages above
  # is no evidence that the request never left, so it stays caller-visible.
  # The cost is coupling to upstream wording.
  #
  # `connection_error` is deliberately retried even though it is not a
  # pre-flight failure: when a connection dies *mid-stream* the server may
  # already have applied the request, so a replayed signal or update can be
  # applied twice. That has been the trade since 0.2.2; matching it here
  # neither introduces nor removes it.
  #
  # `@doc false`: exposed only so the classification is unit-testable.
  @doc false
  def transport_dead_error?({:error, %GRPC.RPCError{status: status, message: message}})
      when is_binary(message) do
    transport_dead_message?(message) or preflight_refusal?(status, message)
  end

  def transport_dead_error?(_), do: false

  defp transport_dead_message?(message) do
    String.starts_with?(message, ":down:") or
      String.starts_with?(message, [":connection_error:", "connection_error:"]) or
      refused_stream?(message)
  end

  defp preflight_refusal?(status, message) do
    status == GRPC.Status.unavailable() and
      String.starts_with?(message, "no healthy connection available")
  end

  # A `:stream_error:` where gun refused the request *before the server could
  # act on it*, so retrying it on a fresh connection is guaranteed not to
  # double-execute:
  #
  #   * `:closing` — gun rejects the cast in its `closing` state (reachable
  #     because the client sets gun `retry: 0` via `connect_retry`), the state
  #     an HTTP/2 GOAWAY drives it into. This is the production case: a periodic
  #     `keepAliveMaxConnectionAge` recycle on the Temporal frontend (or an
  #     ingress in front of it) that otherwise leaks as `code: 13`.
  #   * `{:goaway, …}` — a stream id above the GOAWAY `last_stream_id`, which
  #     RFC 7540 guarantees the server did not process.
  #
  # Deliberately NOT matched: a server-sent RST (`{:stream_error, :cancel, …}`,
  # "Stream reset by server") or a mid-flight `:closed`. The server may have
  # processed the request before the reset, so an automatic retry of a
  # non-idempotent RPC (signal / update) could double-apply — those keep
  # surfacing as `code: 13` for the caller to decide.
  # grpc < 1.0.6 tags these as `":stream_error: …"`; elixir-grpc/grpc#586 drops the
  # leading colon. Match both so a grpc bump cannot silently disable this path.
  defp refused_stream?(message) do
    String.starts_with?(message, [":stream_error:", "stream_error:"]) and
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
