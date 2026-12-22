defmodule Bree.Jobs.Sweep do
  @moduledoc """
  Looks for work that's recorded and that nothing is doing, every minute:

    * `builds` that are running without a run, as after a restart;
    * `runtimes` that are missing, unfinished or built from an older spec;
    * `slack` messages not yet handled, and replies not yet posted;
    * `github` mentions not yet taken in, and comments not yet posted (ADR 0036);
    * `tasks` due to expire, and sandboxes of ended tasks (ADR 0032).
    * `approvals` nobody decided in time (ADR 0035), and tool call results
      kept for retries;
    * `apps`' expired credentials, access tokens, links and used assertion ids
      (ADR 0039).
  """
  use Oban.Worker,
    queue: :sweeps,
    max_attempts: 1,
    unique: [period: :infinity, keys: [:what], states: [:available, :scheduled, :executing]]

  # A node without an instance can't run what a sweep finds.
  @impl true
  def perform(%Oban.Job{args: %{"what" => what}}) do
    if Bree.Instance.live?(), do: sweep(what), else: :ok
  end

  defp sweep("builds"), do: Bree.Builds.sweep()
  defp sweep("runtimes"), do: Bree.Runtimes.sweep()
  defp sweep("slack"), do: Bree.Slack.Sweeper.sweep()
  defp sweep("github"), do: Bree.GitHub.Sweeper.sweep()
  defp sweep("tasks"), do: Bree.Tasks.Expiry.sweep()
  defp sweep("apps"), do: Bree.Apps.Tokens.sweep()

  defp sweep("approvals") do
    Bree.Approvals.expire_due()
    Bree.Tools.Approvals.forget_results()
  end
end
