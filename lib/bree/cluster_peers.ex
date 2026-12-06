defmodule Bree.ClusterPeers do
  @moduledoc """
  Keeps this node connected to a fixed list of peers, for core nodes run side
  by side on one machine in development, where `DNSCluster` can't name them
  (`BREE_CLUSTER_NODES`). Ignored when the list is empty.
  """
  use GenServer
  require Logger

  @interval_ms 2_000

  def start_link(peers), do: GenServer.start_link(__MODULE__, peers, name: __MODULE__)

  @impl true
  def init(peers) do
    case Enum.reject(peers, &(&1 == node())) do
      [] ->
        :ignore

      peers ->
        :ok = :net_kernel.monitor_nodes(true)
        send(self(), :connect)
        {:ok, peers}
    end
  end

  @impl true
  def handle_info(:connect, peers) do
    for peer <- peers, peer not in Node.list(), do: Node.connect(peer)
    Process.send_after(self(), :connect, @interval_ms)
    {:noreply, peers}
  end

  def handle_info({:nodeup, peer}, peers) do
    Logger.info("core peer connected: #{peer}")
    {:noreply, peers}
  end

  def handle_info({:nodedown, peer}, peers) do
    Logger.warning("core peer disconnected: #{peer}")
    {:noreply, peers}
  end
end
