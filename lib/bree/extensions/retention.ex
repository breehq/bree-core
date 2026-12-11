defmodule Bree.Extensions.Retention do
  @moduledoc """
  How long extension data is kept: raw events 72 hours by default, except
  those a pending delivery still needs; the journal and finished deliveries
  30 days.
  """

  import Ecto.Query
  alias Bree.Repo

  def prune do
    now = DateTime.utc_now()
    event_hours = config(:event_hours, 72)
    journal_days = config(:journal_days, 30)

    Repo.system(fn ->
      Repo.query!(
        """
        DELETE FROM events WHERE id IN (
          SELECT e.id FROM events e
          WHERE e.received_at < $1
            AND NOT EXISTS (SELECT 1 FROM extension_deliveries d WHERE d.event_id = e.id AND d.status = 'pending')
          LIMIT 5000)
        """,
        [DateTime.add(now, -event_hours, :hour)]
      )

      Repo.delete_all(
        from d in Bree.Extensions.Delivery,
          where:
            d.status in ["done", "skipped"] and
              d.finished_at < ^DateTime.add(now, -journal_days, :day)
      )
    end)

    Bree.Extensions.Journal.prune(DateTime.add(now, -journal_days, :day))
    :ok
  end

  defp config(key, default), do: Application.get_env(:bree, Bree.Extensions, [])[key] || default
end
