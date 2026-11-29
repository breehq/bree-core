defmodule Bree.Agents.Sweeper do
  @moduledoc """
  Starts a server for every agent with messages queued or sent, or a run
  running, and no server: after the core restarts, and for a kick that raced a stopping server.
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
    for agent <- Agents.agents_with_work(),
        Server.whereis(agent.id) == nil,
        do: Server.kick(agent)

    Process.send_after(self(), :sweep, interval())
    {:noreply, state}
  end

  defp enabled?, do: Application.get_env(:bree, __MODULE__, [])[:enabled] != false
  defp interval, do: Application.get_env(:bree, __MODULE__, [])[:interval_ms] || 10_000
end
