defmodule TemporalEx.ClientTest do
  use ExUnit.Case

  alias GRPC.Transport.Utils
  alias TemporalEx.{Client, WorkflowHandle}
  alias TemporalEx.Test.{Live, TcpProxy}

  describe "start_link/1" do
    test "starts with default options" do
      assert {:ok, pid} = Client.start_link()
      assert Process.alive?(pid)
      GenServer.stop(pid)
    end

    test "starts with custom name" do
      assert {:ok, pid} = Client.start_link(name: :test_temporal_client)
      assert Process.alive?(pid)
      assert Process.whereis(:test_temporal_client) == pid
      GenServer.stop(pid)
    end

    test "stores configured namespace" do
      {:ok, pid} = Client.start_link(namespace: "my-namespace")
      assert Client.namespace(pid) == "my-namespace"
      GenServer.stop(pid)
    end

    test "defaults namespace to 'default'" do
      {:ok, pid} = Client.start_link()
      assert Client.namespace(pid) == "default"
      GenServer.stop(pid)
    end

    test "stores configured data converter" do
      {:ok, pid} = Client.start_link(data_converter: TemporalEx.DataConverter.Json)
      assert Client.data_converter(pid) == TemporalEx.DataConverter.Json
      GenServer.stop(pid)
    end

    test "defaults data converter to Json" do
      {:ok, pid} = Client.start_link()
      assert Client.data_converter(pid) == TemporalEx.DataConverter.Json
      GenServer.stop(pid)
    end

    test "an option given as nil counts as not given" do
      {:ok, pid} =
        Client.start_link(
          target: closed_target(),
          namespace: nil,
          identity: nil,
          data_converter: nil,
          call_timeout: nil,
          adapter_opts: nil
        )

      assert {:error, "Temporal connection error:" <> _} =
               Client.rpc(pid, :get_system_info, system_info())

      assert Client.namespace(pid) == "default"
      assert Client.identity(pid) == "temporal_ex@#{node()}"
      assert Client.data_converter(pid) == TemporalEx.DataConverter.Json
      GenServer.stop(pid)
    end

    test "connects to the target with the given TLS files, as a map or a keyword list" do
      test_pid = self()

      connect_fun = fn server, opts ->
        send(test_pid, {:connect, server, opts})
        {:error, :refused}
      end

      for tls <- [%{ca_cert_file: __ENV__.file}, [ca_cert_file: __ENV__.file]] do
        {:ok, pid} =
          Client.start_link(target: "ns.tmprl.cloud:7233", tls: tls, connect_fun: connect_fun)

        {:error, _} = Client.rpc(pid, :get_system_info, system_info())

        assert_receive {:connect, "https://ns.tmprl.cloud:7233", opts}
        assert opts[:cred].ssl[:cacertfile] == __ENV__.file
        GenServer.stop(pid)
      end
    end

    test "speaks TLS when it is given only a CA certificate" do
      {:ok, server} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(server)

      {:ok, pid} =
        Client.start_link(
          target: "127.0.0.1:#{port}",
          api_key: "s3cr3t",
          tls: %{ca_cert_file: CAStore.file_path()}
        )

      spawn(fn -> Client.rpc(pid, :get_system_info, system_info()) end)
      {:ok, socket} = :gen_tcp.accept(server, 5_000)
      {:ok, <<first_byte, _::binary>>} = :gen_tcp.recv(socket, 0, 5_000)

      # A TLS handshake. In plain text it would be the "P" of HTTP/2's "PRI".
      assert first_byte == 22

      :gen_tcp.close(socket)
      GenServer.stop(pid)
    end

    test "signs each call with the API key and the namespace of that call" do
      connect_fun = fn _server, _opts -> {:ok, dying_channel([])} end
      {:ok, pid} = Client.start_link(api_key: "s3cr3t", connect_fun: connect_fun)

      assert {:ok, _channel, metadata} = GenServer.call(pid, {:checkout, "other-ns"})
      assert metadata == %{"temporal-namespace" => "other-ns", "authorization" => "Bearer s3cr3t"}
      GenServer.stop(pid)
    end

    test "keeps the API key out of what crash reports and :sys.get_status print" do
      {:ok, pid} = Client.start_link(api_key: "s3cr3t")
      refute inspect(:sys.get_status(pid), limit: :infinity) =~ "s3cr3t"
      GenServer.stop(pid)
    end
  end

  describe "mTLS key files" do
    @describetag :tmp_dir

    # The client writes to System.tmp_dir!/0; its own directory shows what stays.
    setup %{tmp_dir: tmp_dir} do
      previous = System.get_env("TMPDIR")
      System.put_env("TMPDIR", tmp_dir)

      on_exit(fn ->
        if previous, do: System.put_env("TMPDIR", previous), else: System.delete_env("TMPDIR")
      end)

      %{
        tls: %{
          client_cert_pem_b64: "-----BEGIN CERTIFICATE-----\ntest\n-----END CERTIFICATE-----",
          client_key_pem_b64: "-----BEGIN PRIVATE KEY-----\ntest\n-----END PRIVATE KEY-----"
        }
      }
    end

    test "are removed when the client stops", %{tmp_dir: tmp_dir, tls: tls} do
      {:ok, pid} = Client.start_link(tls: tls)
      assert [_cert, _key] = File.ls!(tmp_dir)

      GenServer.stop(pid)
      assert File.ls!(tmp_dir) == []
    end

    @tag :capture_log
    test "are not left behind by a client that fails to start", %{tmp_dir: tmp_dir, tls: tls} do
      Process.flag(:trap_exit, true)

      assert {:error, {%ArgumentError{}, _stacktrace}} =
               Client.start_link(tls: Map.put(tls, :ca_cert_file, "/nowhere/ca.pem"))

      assert {:error, {:function_clause, _stacktrace}} =
               Client.start_link(tls: tls, api_key: :not_a_string)

      for target <- ["http://temporal:7233", "HTTP://temporal:7233"] do
        assert {:error, {%ArgumentError{message: "an http:// target" <> _}, _stacktrace}} =
                 Client.start_link(tls: tls, target: target)
      end

      assert File.ls!(tmp_dir) == []
    end
  end

  describe "rpc/4" do
    test "returns connection error when server is not reachable" do
      {:ok, pid} = Client.start_link(target: closed_target())

      request = %Temporal.Api.Workflowservice.V1.GetSystemInfoRequest{}
      result = Client.rpc(pid, :get_system_info, request, timeout: 2_000)

      assert {:error, "Temporal connection error:" <> _} = result

      GenServer.stop(pid)
    end

    # The client must not stick on a corpse channel; it invalidates, reconnects,
    # and retries the same call once so a single blip is invisible when the
    # server is reachable again.
    test "retries once after the connection process dies mid-RPC with :normal" do
      # Unreachable target: first attempt dies on the planted channel, retry
      # re-runs GRPC.Stub.connect and surfaces a connection error — never a
      # sticky `connection_error: :normal` on subsequent calls.
      {:ok, pid} = Client.start_link(target: closed_target())

      install_dying_channel!(pid, exit_reason: :normal)

      request = %Temporal.Api.Workflowservice.V1.GetSystemInfoRequest{}

      # Transparent retry: caller sees the reconnect attempt, not the first
      # error (target is down so reconnect fails with connect error).
      assert {:error, "Temporal connection error:" <> _} =
               Client.rpc(pid, :get_system_info, request, timeout: 2_000)

      assert :sys.get_state(pid).channel == nil

      # Still not stuck on a corpse — another call also tries a fresh connect.
      assert {:error, "Temporal connection error:" <> _} =
               Client.rpc(pid, :get_system_info, request, timeout: 2_000)

      GenServer.stop(pid)
    end

    # grpc's connection process stops with `{:shutdown, {:gun_down, reason}}`
    # when gun dies, and with `:shutdown` when its supervisor stops it. A
    # request queued behind either stop never reached gun, so it is retried.
    test "retries once when the connection process stops with a shutdown reason" do
      {:ok, pid} = Client.start_link(target: closed_target())
      request = %Temporal.Api.Workflowservice.V1.GetSystemInfoRequest{}

      for reason <- [:shutdown, {:shutdown, {:gun_down, :closed}}] do
        install_dying_channel!(pid, exit_reason: reason)

        assert {:error, "Temporal connection error:" <> _} =
                 Client.rpc(pid, :get_system_info, request, timeout: 2_000)

        assert :sys.get_state(pid).channel == nil
      end

      GenServer.stop(pid)
    end

    test "retries once when the connection process is already dead" do
      {:ok, pid} = Client.start_link(target: closed_target())

      # grpc refuses the RPC before sending it: "no healthy connection available".
      install_dead_channel!(pid)

      request = %Temporal.Api.Workflowservice.V1.GetSystemInfoRequest{}

      assert {:error, "Temporal connection error:" <> _} =
               Client.rpc(pid, :get_system_info, request, timeout: 2_000)

      assert :sys.get_state(pid).channel == nil

      GenServer.stop(pid)
    end

    # A second copy of these could do harm, but there was no first one.
    test "retries once whatever the request, when it was never sent" do
      {:ok, pid} = Client.start_link(target: closed_target())

      # Dead before grpc looks, and between its look and its call.
      deaths = [&install_dead_channel!/1, &install_dying_channel!(&1, exit_reason: :noproc)]

      for {rpc_name, request} <- unrecognisable_requests(), install_channel! <- deaths do
        install_channel!.(pid)

        assert {:error, "Temporal connection error:" <> _} =
                 Client.rpc(pid, rpc_name, request, timeout: 2_000)
      end

      GenServer.stop(pid)
    end

    test "does not repeat a request that Temporal could not recognise" do
      {:ok, pid} = Client.start_link(target: closed_target())

      for {rpc_name, request} <- unrecognisable_requests() do
        install_dying_channel!(pid, exit_reason: :normal)

        assert {:error, %GRPC.RPCError{message: "connection_error: :normal"}} =
                 Client.rpc(pid, rpc_name, request, timeout: 2_000)

        assert :sys.get_state(pid).channel == nil
      end

      GenServer.stop(pid)
    end

    test "transport death triggers a second connect attempt on the same rpc" do
      # Without a live Temporal we cannot assert a successful retry body;
      # prove the retry *path* instead: connect is invoked twice per rpc
      # when the first channel dies mid-RPC.
      {:ok, attempts} = Agent.start_link(fn -> 0 end)

      connect_fun = fn _server, _opts ->
        n = Agent.get_and_update(attempts, fn c -> {c + 1, c + 1} end)

        case n do
          1 ->
            {:ok, dying_channel(exit_reason: :normal)}

          _ ->
            # Second checkout: deterministic connect failure without Temporal.
            {:error, :econnrefused}
        end
      end

      {:ok, pid} = Client.start_link(target: closed_target(), connect_fun: connect_fun)

      request = %Temporal.Api.Workflowservice.V1.GetSystemInfoRequest{}

      assert {:error, "Temporal connection error:" <> _} =
               Client.rpc(pid, :get_system_info, request, timeout: 2_000)

      # checkout #1 (dying) + reconnect after invalidate = 2 connect attempts
      assert Agent.get(attempts, & &1) == 2

      GenServer.stop(pid)
    end

    test "returns the second transport death instead of retrying again" do
      {:ok, attempts} = Agent.start_link(fn -> 0 end)

      connect_fun = fn _server, _opts ->
        Agent.update(attempts, &(&1 + 1))
        {:ok, dying_channel(exit_reason: :normal)}
      end

      {:ok, pid} = Client.start_link(connect_fun: connect_fun)

      assert {:error, %GRPC.RPCError{message: "connection_error: :normal"}} =
               Client.rpc(pid, :get_system_info, system_info(), timeout: 2_000)

      assert Agent.get(attempts, & &1) == 2

      GenServer.stop(pid)
    end

    test "the retry gets what is left of the timeout, not all of it again" do
      test_pid = self()

      connect_fun = fn _server, _opts ->
        {:ok, dying_channel(lifetime: 300, report_to: test_pid)}
      end

      {:ok, pid} = Client.start_link(connect_fun: connect_fun)

      {:error, _} = Client.rpc(pid, :get_system_info, system_info(), timeout: 5_000)

      assert_received {:request, first_headers}
      assert_received {:request, second_headers}
      assert grpc_timeout(first_headers) - grpc_timeout(second_headers) >= 300

      GenServer.stop(pid)
    end

    test "is not retried when its timeout has run out" do
      test_pid = self()

      connect_fun = fn _server, _opts ->
        {:ok, dying_channel(lifetime: 300, report_to: test_pid)}
      end

      {:ok, pid} = Client.start_link(connect_fun: connect_fun)

      assert {:error, %GRPC.RPCError{message: "connection_error: :normal"}} =
               Client.rpc(pid, :get_system_info, system_info(), timeout: 200)

      assert_received {:request, _headers}
      refute_received {:request, _headers}

      GenServer.stop(pid)
    end

    test "a caller reporting an old channel does not drop the one that replaced it" do
      {:ok, pid} = Client.start_link(target: closed_target())
      install_dying_channel!(pid, [])
      current = :sys.get_state(pid).channel

      GenServer.cast(pid, {:invalidate, dying_channel([])})
      assert :sys.get_state(pid).channel == current

      GenServer.cast(pid, {:invalidate, current})
      assert :sys.get_state(pid).channel == nil

      GenServer.stop(pid)
    end

    # The client connects inside the caller's checkout, and by default both wait 5s.
    test "a connect that outlasts the caller's timeout is an error, not an exit" do
      connect_fun = fn _server, _opts ->
        Process.sleep(500)
        {:error, :unreachable}
      end

      {:ok, pid} = Client.start_link(connect_fun: connect_fun)

      assert {:error, "Temporal connection error: :timeout"} =
               Client.rpc(pid, :get_system_info, system_info(), timeout: 100)

      GenServer.stop(pid)
    end

    test "namespace reads stay responsive while an RPC awaits gun" do
      # Before offloading I/O from the GenServer, a mid-flight RPC blocked
      # every other call (including cheap namespace reads) for the full gun
      # await — the pipex EventSubscriber `get_namespace` timeout storm.
      {:ok, pid} = Client.start_link(target: closed_target(), namespace: "zn-prod")

      install_dying_channel!(pid, exit_reason: :normal, hold_until_released_by: self())

      request = %Temporal.Api.Workflowservice.V1.GetSystemInfoRequest{}

      rpc_task =
        Task.async(fn ->
          Client.rpc(pid, :get_system_info, request, timeout: 2_000)
        end)

      # The RPC has checked out the channel and is blocked on the connection.
      assert_receive {:holding_request, conn_pid}, 1_000

      {elapsed_us, namespace} = :timer.tc(fn -> Client.namespace(pid) end)
      assert namespace == "zn-prod"
      # Must not wait on the held RPC — GenServer is free during the request.
      assert elapsed_us < 100_000

      send(conn_pid, :release)
      _ = Task.await(rpc_task, 5_000)
      GenServer.stop(pid)
    end

    test "namespace/data_converter reads stay lock-free while the GenServer blocks in connect" do
      # The production `get_namespace` timeout storm: a concurrent caller
      # sits inside `handle_call({:checkout})` running a slow connect, pinning
      # the mailbox. Metadata reads are served from persistent_term, so they
      # must not queue behind that connect — before this they timed out at 5s.
      test_pid = self()

      slow_connect = fn _server, _opts ->
        send(test_pid, :connecting)
        Process.sleep(1_000)
        {:error, :simulated_unreachable}
      end

      {:ok, pid} =
        Client.start_link(
          target: closed_target(),
          namespace: "blocked-ns",
          connect_fun: slow_connect
        )

      request = %Temporal.Api.Workflowservice.V1.GetSystemInfoRequest{}

      # Kick a checkout from another process so the GenServer is stuck in connect.
      _ = spawn(fn -> Client.rpc(pid, :get_system_info, request, timeout: 3_000) end)
      assert_receive :connecting, 1_000

      {ns_us, namespace} = :timer.tc(fn -> Client.namespace(pid) end)
      {dc_us, converter} = :timer.tc(fn -> Client.data_converter(pid) end)

      assert namespace == "blocked-ns"
      assert converter == TemporalEx.DataConverter.Json
      # Must not wait on the 1s connect hold — persistent_term, not GenServer.call.
      assert ns_us < 100_000
      assert dc_us < 100_000

      GenServer.stop(pid)
    end

    test "reads stay lock-free however a client blocked in connect is referred to" do
      # start_link returns a pid even when a name is registered, and the docs are
      # pid-first — so a caller may hold the pid of a named client. Every kind of
      # reference must reach the cache, not fall back to the GenServer, or it
      # would time out behind a blocking connect.
      test_pid = self()

      slow_connect = fn _server, _opts ->
        send(test_pid, :connecting)
        Process.sleep(1_000)
        {:error, :simulated_unreachable}
      end

      for name <- [:meta_named_blocked_client, {:global, :meta_global_blocked_client}] do
        {:ok, pid} =
          Client.start_link(name: name, namespace: "named-ns", connect_fun: slow_connect)

        spawn(fn -> Client.rpc(name, :get_system_info, system_info(), timeout: 3_000) end)
        assert_receive :connecting, 1_000

        for client <- [name, pid] do
          {us, namespace} = :timer.tc(fn -> Client.namespace(client) end)
          assert {client, namespace} == {client, "named-ns"}
          assert us < 100_000
        end

        GenServer.stop(pid)
      end
    end
  end

  describe "transport_dead_error?/1" do
    # A production regression. grpc >= 1.0.6 refuses an RPC before sending it
    # when the channel's connection process is gone — `GRPC.Stub`'s private
    # `fallback_channel/1` returns UNAVAILABLE "no healthy connection available
    # for #Reference<…>". Temporal recycles every connection about
    # every five minutes, so that window is routine; unmatched, it leaked to
    # callers and pipex's RunReconciler skipped runs. Nothing was transmitted,
    # so the retry cannot double-apply.
    test "classifies grpc's pre-flight refusal as transport-dead" do
      assert Client.transport_dead_error?(
               {:error,
                %GRPC.RPCError{
                  status: 14,
                  message: "no healthy connection available for #{inspect(make_ref())}"
                }}
             )
    end

    # Deliberately NOT status-based. An UNAVAILABLE carrying neither a transport
    # tag nor the pre-flight wording is no evidence that the request never
    # left, so it must stay caller-visible.
    test "does not retry an UNAVAILABLE on status alone" do
      refute Client.transport_dead_error?(
               {:error, %GRPC.RPCError{status: 14, message: "service is shutting down"}}
             )
    end

    # Nor on wording alone: the pre-flight refusal is always UNAVAILABLE, so the
    # same phrase under another status is something else.
    test "does not retry the pre-flight wording under another status" do
      refute Client.transport_dead_error?(
               {:error,
                %GRPC.RPCError{
                  status: 2,
                  message: "no healthy connection available for #{inspect(make_ref())}"
                }}
             )
    end

    # The transient transport failures do_rpc/6 reconnects + retries once (see
    # the retry-path tests above). Everything else is a real error the caller
    # must handle — never silently retried.
    test "classifies connection errors as transport-dead" do
      assert Client.transport_dead_error?(
               {:error, %GRPC.RPCError{message: "connection_error: :closed"}}
             )

      refute Client.transport_dead_error?(
               {:error, %GRPC.RPCError{message: "workflow failed: upstream connection_error"}}
             )
    end

    # The same event in gun's other wording, which carries its reason after an error.
    test "classifies a connection closed under the request as transport-dead" do
      for reason <- [
            ":closed",
            "{:closed, {:error, :closed}}",
            "{:closed, {:error, :econnreset}}"
          ] do
        assert Client.transport_dead_error?(
                 {:error, %GRPC.RPCError{message: "stream_error: #{reason}"}}
               )
      end
    end

    # A stream the peer refused before processing it: gun's `closing` state (the
    # HTTP/2 GOAWAY a keepAliveMaxConnectionAge recycle drives it into) or a
    # `{:goaway, …}` above last_stream_id.
    test "retries a refused / GOAWAY stream (guaranteed not processed)" do
      assert Client.transport_dead_error?(
               {:error, %GRPC.RPCError{message: "stream_error: :closing"}}
             )

      assert Client.transport_dead_error?(
               {:error,
                %GRPC.RPCError{
                  message: ~s(stream_error: {:goaway, :no_error, "The connection is going away."})
                }}
             )
    end

    # It ends one request on a connection that works. The caller sees `code: 13`
    # and decides.
    test "leaves a stream that the server reset for the caller" do
      refute Client.transport_dead_error?(
               {:error,
                %GRPC.RPCError{
                  message: ~s(stream_error: {:stream_error, :cancel, "Stream reset by server."})
                }}
             )
    end

    test "leaves a real server-side error for the caller (not retried)" do
      refute Client.transport_dead_error?(
               {:error, %GRPC.RPCError{status: 5, message: "workflow not found"}}
             )

      # A slow server is not a dead one: keepalive, not the deadline, detects
      # a silent peer.
      refute Client.transport_dead_error?(
               {:error,
                %GRPC.RPCError{
                  status: GRPC.Status.deadline_exceeded(),
                  message: "Deadline expired"
                }}
             )

      refute Client.transport_dead_error?({:ok, :whatever})
      refute Client.transport_dead_error?({:error, "some non-RPC string"})
    end
  end

  # The tests below run against a local Temporal dev server on 7233, through
  # TcpProxy when they need the connection to go silent without closing. They
  # are tagged :temporal and skipped when nothing answers there (test_helper.exs).

  describe "call_timeout" do
    @describetag :temporal

    setup :silent_client

    @tag call_timeout: 300
    test "is the default timeout of every RPC", %{client: client} do
      {elapsed_ms, result} = timed(fn -> Client.rpc(client, :get_system_info, system_info()) end)

      assert {:error, %GRPC.RPCError{status: status}} = result
      assert status == GRPC.Status.deadline_exceeded()
      assert elapsed_ms < 2_000
    end

    @tag call_timeout: 300
    test "a per-call :timeout overrides it", %{client: client} do
      {elapsed_ms, result} =
        timed(fn -> Client.rpc(client, :get_system_info, system_info(), timeout: 1_000) end)

      assert {:error, %GRPC.RPCError{}} = result
      assert elapsed_ms >= 900
    end

    @tag call_timeout: 300
    test "an explicit timeout: nil falls back to it", %{client: client} do
      {elapsed_ms, result} =
        timed(fn -> Client.rpc(client, :get_system_info, system_info(), timeout: nil) end)

      assert {:error, %GRPC.RPCError{status: status}} = result
      assert status == GRPC.Status.deadline_exceeded()
      assert elapsed_ms < 2_000
    end

    # Each of these used to drop the caller's :timeout and wait the client's
    # default instead (5s here).
    test "top-level functions pass a per-call :timeout on", %{client: client} do
      calls = [
        start_workflow: fn opts ->
          TemporalEx.start_workflow(client, "Wf", [], [id: "w", task_queue: "q"] ++ opts)
        end,
        signal_with_start: fn opts ->
          TemporalEx.signal_with_start(
            client,
            "Wf",
            [],
            "sig",
            [],
            [id: "w", task_queue: "q"] ++ opts
          )
        end,
        list_workflows: &TemporalEx.list_workflows(client, "", &1),
        count_workflows: &TemporalEx.count_workflows(client, "", &1),
        get_system_info: &TemporalEx.get_system_info(client, &1),
        create_schedule: fn opts ->
          TemporalEx.create_schedule(
            client,
            "s",
            [
              spec: [intervals: [[every: 60]]],
              action: [workflow_type: "Wf", workflow_id: "w", task_queue: "q"]
            ] ++ opts
          )
        end,
        list_schedules: &TemporalEx.list_schedules(client, &1)
      ]

      for {name, call} <- calls do
        {elapsed_ms, result} = timed(fn -> call.(timeout: 200) end)
        assert {:error, _} = result, "#{name}: #{inspect(result)}"
        assert elapsed_ms < 2_000, "#{name} ignored :timeout (#{elapsed_ms}ms)"
      end
    end
  end

  # A connection recycle can lose the reply to a request that Temporal applied.
  # The client then sends the request again on a new connection.
  describe "an RPC whose reply is lost" do
    @describetag :temporal

    setup do
      {:ok, proxy} = start_supervised({TcpProxy, 7233})

      # Short, but not so short that a busy machine misses a ping.
      {:ok, client} =
        Client.start_link(
          target: "127.0.0.1:#{TcpProxy.port(proxy)}",
          adapter_opts: [http2_opts: %{keepalive: 500}]
        )

      assert {:ok, _} = Client.rpc(client, :get_system_info, system_info())
      :ok = TcpProxy.drop_replies(proxy)
      %{proxy: proxy, client: client}
    end

    test "is a signal recorded once", %{proxy: proxy, client: client} do
      handle = Live.start_workflow(Live.connect(), Live.unique("queue"))

      assert :ok = WorkflowHandle.signal(%{handle | client: client}, "s", [1])

      assert TcpProxy.connections(proxy) == 2
      handle = %{handle | client: Live.connect()}
      assert [_] = Live.events(handle, :EVENT_TYPE_WORKFLOW_EXECUTION_SIGNALED)
    end

    # pipex passes `request_id: ""` when it has none.
    test "is a workflow started, not one that was already there", %{proxy: proxy, client: client} do
      assert {:ok, %WorkflowHandle{}} =
               TemporalEx.start_workflow(client, "Wf", [],
                 id: Live.unique("workflow"),
                 task_queue: Live.unique("queue"),
                 run_timeout: 60,
                 request_id: ""
               )

      assert TcpProxy.connections(proxy) == 2
    end

    # The copy would end the workflow that has the ID by then.
    test "is not sent again if it is a terminate", %{proxy: proxy, client: client} do
      direct = Live.connect()
      queue = Live.unique("queue")
      %{workflow_id: id} = terminated = Live.start_workflow(direct, queue)

      terminate =
        Task.async(fn ->
          client |> TemporalEx.get_workflow_handle(id) |> WorkflowHandle.terminate()
        end)

      assert {:error, :workflow_terminated} = WorkflowHandle.result(terminated)
      next = Live.start_workflow(direct, queue, id: id)

      assert {:error, %TemporalEx.Error.RPCError{code: :unavailable}} = Task.await(terminate)
      assert TcpProxy.connections(proxy) == 1
      assert {:error, :no_close_event} = WorkflowHandle.result(next, timeout: 0)
      :ok = WorkflowHandle.terminate(next)
    end
  end

  describe "an RPC whose connection is closed" do
    @describetag :temporal

    # gun reports the close twice, and each call gets the report that arrives
    # first. With this many calls both occur.
    test "is sent again, and a signal recorded once" do
      {:ok, proxy} = start_supervised({TcpProxy, 7233})
      {:ok, client} = Client.start_link(target: "127.0.0.1:#{TcpProxy.port(proxy)}")
      handle = Live.start_workflow(Live.connect(), Live.unique("queue"))
      recorded = fn -> length(Live.events(handle, :EVENT_TYPE_WORKFLOW_EXECUTION_SIGNALED)) end

      for {how, total} <- [close: 10, reset: 20, close: 30, reset: 40] do
        assert {:ok, _} = Client.rpc(client, :get_system_info, system_info())
        :ok = TcpProxy.drop_replies(proxy)

        signals =
          for _ <- 1..10 do
            Task.async(fn -> WorkflowHandle.signal(%{handle | client: client}, "s") end)
          end

        assert Live.eventually(fn -> recorded.() == total end)
        :ok = TcpProxy.close(proxy, how)

        assert Enum.uniq(Task.await_many(signals)) == [:ok]
        assert recorded.() == total
      end
    end

    test "is not sent again if it is a terminate" do
      {:ok, proxy} = start_supervised({TcpProxy, 7233})
      {:ok, client} = Client.start_link(target: "127.0.0.1:#{TcpProxy.port(proxy)}")
      direct = Live.connect()
      queue = Live.unique("queue")

      for how <- [:close, :reset, :close, :reset] do
        assert {:ok, _} = Client.rpc(client, :get_system_info, system_info())
        %{workflow_id: id} = terminated = Live.start_workflow(direct, queue)
        :ok = TcpProxy.drop_replies(proxy)

        terminate =
          Task.async(fn ->
            client |> TemporalEx.get_workflow_handle(id) |> WorkflowHandle.terminate()
          end)

        assert {:error, :workflow_terminated} = WorkflowHandle.result(terminated)
        next = Live.start_workflow(direct, queue, id: id)
        :ok = TcpProxy.close(proxy, how)

        assert {:error, %TemporalEx.Error.RPCError{}} = Task.await(terminate)
        assert {:error, :no_close_event} = WorkflowHandle.result(next, timeout: 0)
        :ok = WorkflowHandle.terminate(next)
      end
    end
  end

  describe "stopping the client" do
    @describetag :temporal

    # Each connected client owns two processes under GRPC.Client.Supervisor:
    # the channel's GRPC.Client.Connection and the gun ConnectionProcess.
    # Clients of earlier tests die with their test process, asynchronously, so
    # wait for those to be gone before taking the baseline.
    setup do
      assert_eventually(fn -> grpc_connections() == 0 end)
    end

    test "GenServer.stop closes its connection" do
      baseline = grpc_connections()
      {:ok, client} = Client.start_link(target: "localhost:7233")
      assert {:ok, _} = Client.rpc(client, :get_system_info, system_info())
      assert grpc_connections() == baseline + 2

      GenServer.stop(client)

      assert_eventually(fn -> grpc_connections() == baseline end)
    end

    test "stray messages and :normal exit signals do not stop it" do
      {:ok, client} = Client.start_link(target: "localhost:7233")
      assert {:ok, _} = Client.rpc(client, :get_system_info, system_info())

      send(client, :stray)
      # From a process other than the parent (gen_server stops on the parent's
      # exit signal before handle_info/2 sees it).
      {sender, ref} = spawn_monitor(fn -> Process.exit(client, :normal) end)
      assert_receive {:DOWN, ^ref, :process, ^sender, :normal}

      assert {:ok, _} = Client.rpc(client, :get_system_info, system_info())
      assert Process.alive?(client)
      GenServer.stop(client)
    end

    @tag :capture_log
    test "supervisor restarts, crashes and shutdown do not leak connections" do
      baseline = grpc_connections()

      {:ok, sup} =
        Supervisor.start_link([{Client, name: :lifecycle_client, target: "localhost:7233"}],
          strategy: :one_for_one
        )

      connect = fn ->
        assert {:ok, _} = Client.rpc(:lifecycle_client, :get_system_info, system_info())
        assert_eventually(fn -> grpc_connections() == baseline + 2 end)
      end

      connect.()

      :ok = Supervisor.terminate_child(sup, Client)
      assert_eventually(fn -> grpc_connections() == baseline end)
      {:ok, _} = Supervisor.restart_child(sup, Client)
      connect.()

      # An exit signal from a linked process (here: sent directly) crashes the
      # client; it still closes its channel before the supervisor restarts it.
      crashed = Process.whereis(:lifecycle_client)
      ref = Process.monitor(crashed)
      Process.exit(crashed, :boom)
      assert_receive {:DOWN, ^ref, :process, ^crashed, :boom}, 1_000
      assert_eventually(fn -> grpc_connections() == baseline end)
      assert_eventually(fn -> Process.whereis(:lifecycle_client) not in [nil, crashed] end)
      connect.()

      Supervisor.stop(sup)
      assert_eventually(fn -> grpc_connections() == baseline end)
    end
  end

  describe "HTTP/2 keepalive" do
    @describetag :temporal

    # Only the interval is shortened; the tolerance is the client's default,
    # so this also proves the defaults merge with caller http2_opts.
    setup do
      {:ok, proxy} = start_supervised({TcpProxy, 7233})

      {:ok, client} =
        Client.start_link(
          target: "127.0.0.1:#{TcpProxy.port(proxy)}",
          adapter_opts: [http2_opts: %{keepalive: 500}]
        )

      %{proxy: proxy, client: client}
    end

    test "a peer that stops answering pings is dropped and the next RPC reconnects",
         %{proxy: proxy, client: client} do
      assert {:ok, _} = Client.rpc(client, :get_system_info, system_info())
      conn_pid = :sys.get_state(client).channel.adapter_payload.conn_pid
      ref = Process.monitor(conn_pid)

      :ok = TcpProxy.blackhole(proxy)

      # Unanswered at the next 500ms tick: closed within ~2 intervals, where
      # without keepalive only the OS would notice (~15 minutes).
      assert_receive {:DOWN, ^ref, :process, ^conn_pid, _reason}, 5_000

      assert {:ok, _} = Client.rpc(client, :get_system_info, system_info())
    end
  end

  defp silent_client(context) do
    {:ok, proxy} = start_supervised({TcpProxy, 7233})

    {:ok, client} =
      Client.start_link(
        target: "127.0.0.1:#{TcpProxy.port(proxy)}",
        call_timeout: Map.get(context, :call_timeout, 5_000)
      )

    assert {:ok, _} = Client.rpc(client, :get_system_info, system_info(), timeout: 10_000)
    :ok = TcpProxy.blackhole(proxy)
    %{client: client}
  end

  defp system_info, do: %Temporal.Api.Workflowservice.V1.GetSystemInfoRequest{}

  # They change something and have no `request_id`.
  defp unrecognisable_requests do
    alias Temporal.Api.Workflowservice.V1, as: Service

    [
      terminate_workflow_execution: %Service.TerminateWorkflowExecutionRequest{},
      delete_workflow_execution: %Service.DeleteWorkflowExecutionRequest{},
      delete_schedule: %Service.DeleteScheduleRequest{},
      update_workflow_execution: %Service.UpdateWorkflowExecutionRequest{}
    ]
  end

  defp timed(fun) do
    {us, result} = :timer.tc(fun)
    {div(us, 1_000), result}
  end

  defp grpc_connections do
    DynamicSupervisor.count_children(GRPC.Client.Supervisor).active
  end

  defp assert_eventually(check, attempts \\ 100) do
    cond do
      check.() -> :ok
      attempts == 0 -> flunk("condition not met within 1s")
      true -> Process.sleep(10) && assert_eventually(check, attempts - 1)
    end
  end

  # ── Channel-death fixtures ──────────────────────────────────────────
  #
  # A port nothing listens on, so "server unreachable" tests do not depend on
  # what happens to run on the machine (a dev Temporal often sits on 7233 and
  # neighbours). Bound by us, then released.
  defp closed_target do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    "127.0.0.1:#{port}"
  end

  # Real grpc >= 1.0 path: the adapter `GenServer.call`s the channel's
  # connection process (`conn_pid`). When that process stops instead of
  # replying, the call exits. grpc 1.1 turns that into a `connection_error`
  # itself; with 1.0.x `invoke_rpc/4` does.

  defp install_dying_channel!(client, opts) do
    put_channel!(client, dying_conn_pid(opts))
  end

  defp install_dead_channel!(client) do
    dead =
      spawn(fn -> :ok end)
      |> tap(fn pid ->
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}, 500
      end)

    put_channel!(client, dead)
  end

  defp dying_channel(opts) do
    channel_for(dying_conn_pid(opts))
  end

  defp dying_conn_pid(opts) do
    reason = Keyword.get(opts, :exit_reason, :normal)
    holder = Keyword.get(opts, :hold_until_released_by)
    listener = Keyword.get(opts, :report_to)

    spawn(fn ->
      receive do
        # grpc >= 1.0 reaches the connection process with a `GenServer.call`,
        # which monitors it before sending, so exiting at once reports `reason`.
        # The request is `{:request, path, headers, body}`; 1.1 adds a deadline.
        {:"$gen_call", _from, request} ->
          if listener, do: send(listener, {:request, elem(request, 2)})
          if holder, do: hold_until_released(holder)
          Process.sleep(Keyword.get(opts, :lifetime, 0))
          exit(reason)
      end
    end)
  end

  defp grpc_timeout(headers) do
    {_, timeout} = List.keyfind(headers, "grpc-timeout", 0)
    Utils.decode_timeout(timeout)
  end

  defp hold_until_released(holder) do
    send(holder, {:holding_request, self()})

    receive do
      :release -> :ok
    end
  end

  defp put_channel!(client, conn_pid) do
    :sys.replace_state(client, fn state -> %{state | channel: channel_for(conn_pid)} end)
  end

  defp channel_for(conn_pid) do
    %GRPC.Channel{
      host: "localhost",
      port: 17_233,
      scheme: "http",
      adapter: GRPC.Client.Adapters.Gun,
      adapter_payload: %{conn_pid: conn_pid},
      codec: GRPC.Codec.Proto
    }
  end
end
