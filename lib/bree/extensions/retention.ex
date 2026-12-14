defmodule Bree.Extensions.Retention do
  @moduledoc """
  How long extension data is kept (ADR 0030): raw events 72 hours by
  default, except those a pending delivery still needs; finished deliveries
  and their journal 30 days (a pending delivery's journal stays, so a retry
  never repeats an effect); done workflow instances, finished agent runs and used or
  orphaned intents 30 days; budget slots a day; the record of what an
  extension made on GitHub 90 days. Workflow instances that never finish
  end by idle expiry (`Bree.Extensions.Idle`, ADR 0034), and are then
  deleted here like any done one.
  """

  alias Bree.Repo

  def prune do
    now = DateTime.utc_now()
    event_hours = config(:event_hours, 72)
    days = config(:journal_days, 30)
    old = DateTime.add(now, -days, :day)

    Repo.system(fn ->
      batch(
        """
        DELETE FROM events WHERE id IN (
          SELECT e.id FROM events e
          WHERE e.received_at < $1
            AND NOT EXISTS (SELECT 1 FROM extension_deliveries d WHERE d.event_id = e.id AND d.status = 'pending')
          LIMIT 5000)
        """,
        [DateTime.add(now, -event_hours, :hour)]
      )

      batch(
        """
        DELETE FROM extension_journal WHERE ctid IN (
          SELECT j.ctid FROM extension_journal j
          JOIN extension_deliveries d ON d.id = j.delivery_id
          WHERE d.status IN ('done', 'skipped') AND d.finished_at < $1
          LIMIT 5000)
        """,
        [old]
      )

      batch(
        """
        DELETE FROM extension_journal WHERE ctid IN (
          SELECT j.ctid FROM extension_journal j
          WHERE j.inserted_at < $1
            AND NOT EXISTS (SELECT 1 FROM extension_deliveries d WHERE d.id = j.delivery_id)
          LIMIT 5000)
        """,
        [old]
      )

      batch(
        "DELETE FROM extension_deliveries WHERE id IN (SELECT id FROM extension_deliveries WHERE status IN ('done', 'skipped') AND finished_at < $1 LIMIT 5000)",
        [old]
      )

      batch(
        "DELETE FROM extension_workflow_instances WHERE id IN (SELECT id FROM extension_workflow_instances WHERE status = 'done' AND done_at < $1 LIMIT 1000)",
        [old]
      )

      batch(
        "DELETE FROM extension_agent_runs WHERE id IN (SELECT id FROM extension_agent_runs WHERE status <> 'running' AND updated_at < $1 LIMIT 5000)",
        [old]
      )

      batch(
        """
        DELETE FROM extension_intents WHERE id IN (
          SELECT i.id FROM extension_intents i
          WHERE i.inserted_at < $1
            AND (i.used_at IS NOT NULL OR NOT EXISTS (SELECT 1 FROM extension_workflow_instances a WHERE a.id = i.workflow_instance_id AND a.status <> 'done'))
          LIMIT 5000)
        """,
        [old]
      )

      batch(
        "DELETE FROM extension_origins WHERE id IN (SELECT id FROM extension_origins WHERE kind LIKE 'slot:%' AND inserted_at < $1 LIMIT 5000)",
        [DateTime.add(now, -1, :day)]
      )

      batch(
        "DELETE FROM extension_origins WHERE id IN (SELECT id FROM extension_origins WHERE kind IN ('task_call', 'slack_message') AND inserted_at < $1 LIMIT 5000)",
        [old]
      )

      batch(
        "DELETE FROM extension_origins WHERE id IN (SELECT id FROM extension_origins WHERE kind LIKE 'github_%' AND inserted_at < $1 LIMIT 5000)",
        [DateTime.add(now, -90, :day)]
      )
    end)

    :ok
  end

  defp batch(sql, params), do: Repo.query!(sql, params)

  defp config(key, default), do: Application.get_env(:bree, Bree.Extensions, [])[key] || default
end
