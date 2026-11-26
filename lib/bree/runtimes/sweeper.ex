defmodule Bree.Runtimes.Sweeper do
  @moduledoc "Provisions front runtimes and environments that are missing, unfinished, or built from an older spec."
  use GenServer
  require Logger
  alias Bree.Runtimes
  alias Bree.Runtimes.Spec

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    if enabled?(), do: send(self(), :sweep)
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    case Spec.current() do
      {:ok, spec} ->
        for org <- Runtimes.needing_work(spec.digest), do: Runtimes.ensure(org)

        for {env, org} <- Bree.Environments.needing_work(spec.digest),
            do: Bree.Environments.ensure(env, org)

      {:error, error} ->
        Logger.error("can't provision runtimes: #{error}")
    end

    Process.send_after(self(), :sweep, interval())
    {:noreply, state}
  end

  defp enabled?, do: Application.get_env(:bree, __MODULE__, [])[:enabled] != false
  defp interval, do: Application.get_env(:bree, __MODULE__, [])[:interval_ms] || 60_000
end
