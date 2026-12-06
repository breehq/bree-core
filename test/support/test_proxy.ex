defmodule Bree.TestProxy do
  @moduledoc """
  A TCP proxy in front of Postgres, for a peer node whose database a test
  takes away: `cut/1` closes its connections and refuses new ones, `hold/1`
  accepts connections and never answers them, `restore/1` passes them again.
  """
  use GenServer

  def start_link(upstream_port), do: GenServer.start_link(__MODULE__, upstream_port)
  def port(proxy), do: GenServer.call(proxy, :port)
  def cut(proxy), do: GenServer.call(proxy, {:mode, :cut})
  def hold(proxy), do: GenServer.call(proxy, {:mode, :hold})
  def restore(proxy), do: GenServer.call(proxy, {:mode, :pass})

  @impl true
  def init(upstream_port) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    proxy = self()
    spawn_link(fn -> accept(listener, proxy) end)
    {:ok, %{port: port, upstream: upstream_port, mode: :pass, pairs: %{}, held: []}}
  end

  defp accept(listener, proxy) do
    {:ok, socket} = :gen_tcp.accept(listener)
    :ok = :gen_tcp.controlling_process(socket, proxy)
    send(proxy, {:accepted, socket})
    accept(listener, proxy)
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.port, state}

  def handle_call({:mode, mode}, _from, state) do
    for socket <- Map.keys(state.pairs) ++ state.held, do: :gen_tcp.close(socket)
    {:reply, :ok, %{state | mode: mode, pairs: %{}, held: []}}
  end

  @impl true
  def handle_info({:accepted, socket}, %{mode: :cut} = state) do
    :gen_tcp.close(socket)
    {:noreply, state}
  end

  def handle_info({:accepted, socket}, %{mode: :hold} = state),
    do: {:noreply, %{state | held: [socket | state.held]}}

  def handle_info({:accepted, socket}, state) do
    {:ok, upstream} = :gen_tcp.connect({127, 0, 0, 1}, state.upstream, [:binary, active: true])
    :ok = :inet.setopts(socket, active: true)

    {:noreply,
     %{state | pairs: state.pairs |> Map.put(socket, upstream) |> Map.put(upstream, socket)}}
  end

  def handle_info({:tcp, socket, data}, state) do
    with %{^socket => other} <- state.pairs, do: :gen_tcp.send(other, data)
    {:noreply, state}
  end

  def handle_info({:tcp_closed, socket}, state) do
    case Map.pop(state.pairs, socket) do
      {nil, _} ->
        {:noreply, state}

      {other, pairs} ->
        :gen_tcp.close(other)
        {:noreply, %{state | pairs: Map.delete(pairs, other)}}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}
end
