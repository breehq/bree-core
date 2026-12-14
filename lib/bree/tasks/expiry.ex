defmodule Bree.Tasks.Expiry do
  @moduledoc """
  Ends tasks by themselves (ADR 0032), from the task sweep: a task whose pull
  request closed, or that's had no activity, for longer than its
  organization's periods. It also enqueues the deletion of every sandbox an
  expired or cancelled task still has, until it's gone.

  The sweep is one Oban job at a time across the cluster; each expiry is
  decided again with the task's row locked, and each deletion holds the
  agent's claim, so no two nodes act on one task.
  """

  import Ecto.Query
  require Logger
  alias Bree.{Jobs, Repo, Tasks}
  alias Bree.Agents.Agent
  alias Bree.Tasks.{Settings, Task}

  def sweep(now \\ Bree.Clock.now()) do
    for org_id <- orgs_due(now), do: isolated(org_id, fn -> expire_due(org_id, now) end)
    for org_id <- orgs_with_sandboxes(), do: isolated(org_id, fn -> delete_sandboxes(org_id) end)
    :ok
  end

  @doc "Expires the organization's tasks that are due at `now`."
  def expire_due(org_id, now \\ Bree.Clock.now()) do
    Repo.with_org(org_id, fn ->
      periods = Tasks.settings_in_effect(org_id)
      closed_cutoff = DateTime.add(now, -periods.pull_request_closed_hours * 3600)
      inactive_cutoff = DateTime.add(now, -periods.inactive_hours * 3600)

      tasks =
        Repo.all(
          from t in Task,
            where:
              t.org_id == ^org_id and t.status in ["idle", "failed"] and
                (t.last_active_at <= ^inactive_cutoff or
                   (t.pull_request_closed_at <= ^closed_cutoff and
                      t.last_active_at <= ^closed_cutoff))
        )

      for task <- tasks, reason = Tasks.due_reason(task, periods, now), reason != nil do
        {:ok, outcome} = Tasks.expire(task, reason, now)
        outcome
      end
    end)
  end

  @doc "Enqueues the deletion of the organization's expired and cancelled tasks' sandboxes."
  def delete_sandboxes(org_id) do
    Repo.with_org(org_id, fn ->
      Repo.all(
        from t in Task,
          join: a in Agent,
          on: a.id == t.agent_id,
          where: t.org_id == ^org_id and t.status in ^Task.ended() and a.status != "deleted"
      )
      |> Enum.each(&Jobs.enqueue(Bree.Jobs.DeleteSandbox.for(&1)))
    end)
  end

  # Only which organizations have work: each is then done in its own scope.
  defp orgs_due(now) do
    Repo.system(fn ->
      Repo.all(
        from t in Task,
          left_join: s in Settings,
          on: s.org_id == t.org_id,
          where:
            t.status in ["idle", "failed"] and
              (t.last_active_at <=
                 fragment(
                   "? - make_interval(hours => coalesce(?, ?))",
                   type(^now, :utc_datetime_usec),
                   s.inactive_hours,
                   ^Settings.effective(%Settings{}).inactive_hours
                 ) or
                 fragment(
                   "? IS NOT NULL AND greatest(?, ?) <= ? - make_interval(hours => coalesce(?, ?))",
                   t.pull_request_closed_at,
                   t.pull_request_closed_at,
                   t.last_active_at,
                   type(^now, :utc_datetime_usec),
                   s.pull_request_closed_hours,
                   ^Settings.effective(%Settings{}).pull_request_closed_hours
                 )),
          distinct: true,
          select: t.org_id
      )
    end)
  end

  defp orgs_with_sandboxes do
    Repo.system(fn ->
      Repo.all(
        from t in Task,
          join: a in Agent,
          on: a.id == t.agent_id,
          where: t.status in ^Task.ended() and a.status != "deleted",
          distinct: true,
          select: t.org_id
      )
    end)
  end

  # One organization's failure doesn't stop the sweep for the others.
  defp isolated(org_id, fun) do
    fun.()
  rescue
    e ->
      Logger.error("task sweep failed: " <> Exception.message(e), org_id: org_id)
  end
end
