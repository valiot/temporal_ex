defmodule TemporalEx.Test.TcpProxy do
  @moduledoc false
  # A TCP proxy in front of a real server. `blackhole/1` makes every connection
  # open so far go silent in both directions while its sockets stay open —
  # what a client sees when a NAT or load balancer drops a flow without a RST.
  # `drop_replies/1` silences only what the server sends, so requests are still
  # applied. `close/2` ends them, with a TCP reset if asked. Connections accepted
  # afterwards are forwarded normally, so a reconnect reaches the server.
  # `delay_replies/2` holds back what the server sends for a while and then
  # delivers all of it.

  use GenServer

  def start_link(upstream_port) do
    GenServer.start_link(__MODULE__, upstream_port)
  end

  def port(proxy), do: GenServer.call(proxy, :port)

  def blackhole(proxy), do: GenServer.call(proxy, {:silence, :both})

  def drop_replies(proxy), do: GenServer.call(proxy, {:silence, :replies})

  def delay_replies(proxy, ms), do: GenServer.call(proxy, {:delay_replies, ms})

  def close(proxy, how) when how in [:close, :reset], do: GenServer.call(proxy, {:end, how})

  # How many connections the proxy has accepted so far.
  def connections(proxy), do: GenServer.call(proxy, :connections)

  @impl true
  def init(upstream_port) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)
    proxy = self()
    spawn_link(fn -> accept_loop(listen, upstream_port, proxy) end)
    {:ok, %{listen: listen, port: port, pipes: [], connections: 0}}
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.port, state}

  def handle_call(:connections, _from, state), do: {:reply, state.connections, state}

  def handle_call({action, _} = order, _from, state)
      when action in [:silence, :delay_replies, :end] do
    Enum.each(state.pipes, &send(&1, order))
    {:reply, :ok, state}
  end

  def handle_call({:pipe, pid}, _from, state) do
    {:reply, :ok, %{state | pipes: [pid | state.pipes], connections: state.connections + 1}}
  end

  defp accept_loop(listen, upstream_port, proxy) do
    {:ok, downstream} = :gen_tcp.accept(listen)

    {:ok, upstream} =
      :gen_tcp.connect({127, 0, 0, 1}, upstream_port, [:binary, active: false])

    pipe = spawn_link(fn -> await_sockets() end)
    :ok = :gen_tcp.controlling_process(downstream, pipe)
    :ok = :gen_tcp.controlling_process(upstream, pipe)
    send(pipe, {:sockets, downstream, upstream})
    :ok = GenServer.call(proxy, {:pipe, pipe})
    accept_loop(listen, upstream_port, proxy)
  end

  defp await_sockets do
    receive do
      {:sockets, downstream, upstream} ->
        :ok = :inet.setopts(downstream, active: true)
        :ok = :inet.setopts(upstream, active: true)
        forward(downstream, upstream, _silenced = nil)
    end
  end

  defp forward(downstream, upstream, silenced) do
    receive do
      {:silence, direction} ->
        forward(downstream, upstream, direction)

      # Until then the replies stay in the mailbox.
      {:delay_replies, ms} ->
        Process.send_after(self(), {:silence, nil}, ms)
        forward(downstream, upstream, :delayed)

      {:end, how} ->
        if how == :reset, do: :inet.setopts(downstream, linger: {true, 0})
        :gen_tcp.close(downstream)
        :gen_tcp.close(upstream)

      {:tcp, ^downstream, data} ->
        unless silenced == :both, do: :gen_tcp.send(upstream, data)
        forward(downstream, upstream, silenced)

      {:tcp, ^upstream, data} when silenced != :delayed ->
        unless silenced, do: :gen_tcp.send(downstream, data)
        forward(downstream, upstream, silenced)

      {:tcp_closed, _socket} ->
        :gen_tcp.close(downstream)
        :gen_tcp.close(upstream)
    end
  end
end
