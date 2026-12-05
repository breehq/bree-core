defmodule Bree.Agents.Sweeper do
  @moduledoc """
  Every few seconds, looks at every agent with messages queued or sent, or a
  run running. One that no live instance owns gets a server here (ADR 0028):
  after a node stops or fails, and for a kick that raced a stopping server.
  One this node owns is told to look for work, in case a kick from another
  node never arrived.
  """
  use GenServer

  alias Bree.Agents
  alias Bree.Agents.Server

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    if enabled?(), do: send(self(), :sweep)
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep()
    Process.send_after(self(), :sweep, interval())
    {:noreply, state}
  end

  @doc false
  def sweep do
    elsewhere = Bree.Claims.owned_elsewhere("agent")

    # A server here is told directly: a kick from another node may not have reached it.
    for agent <- Agents.agents_with_work(), agent.id not in elsewhere do
      case Server.whereis(agent.id) do
        nil -> Server.kick(agent)
        pid -> GenServer.cast(pid, :kick)
      end
    end

    :ok
  end

  defp enabled?, do: Application.get_env(:bree, __MODULE__, [])[:enabled] != false
  defp interval, do: Application.get_env(:bree, __MODULE__, [])[:interval_ms] || 10_000
end
