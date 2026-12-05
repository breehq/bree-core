defmodule Bree.Jobs.Sweep do
  @moduledoc """
  Looks for work that's recorded and that nothing is doing, every minute:

    * `builds` that are running without a run, as after a restart;
    * `runtimes` that are missing, unfinished or built from an older spec;
    * `slack` messages not yet handled, and replies not yet posted.
  """
  use Oban.Worker,
    queue: :sweeps,
    max_attempts: 1,
    unique: [period: :infinity, keys: [:what], states: [:available, :scheduled, :executing]]

  @impl true
  def perform(%Oban.Job{args: %{"what" => "builds"}}), do: Bree.Builds.sweep()
  def perform(%Oban.Job{args: %{"what" => "runtimes"}}), do: Bree.Runtimes.sweep()
  def perform(%Oban.Job{args: %{"what" => "slack"}}), do: Bree.Slack.Sweeper.sweep()
end
