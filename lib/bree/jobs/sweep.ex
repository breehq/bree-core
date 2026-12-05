defmodule Bree.Jobs.Sweep do
  @moduledoc """
  Looks for work that's recorded and that nothing is doing, every minute:
  `builds` that are running without a run, as after a restart.
  """
  use Oban.Worker,
    queue: :sweeps,
    max_attempts: 1,
    unique: [period: :infinity, keys: [:what], states: [:available, :scheduled, :executing]]

  @impl true
  def perform(%Oban.Job{args: %{"what" => "builds"}}), do: Bree.Builds.sweep()
end
