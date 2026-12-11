defmodule Bree.Extensions.Schedules do
  @moduledoc """
  Extensions' schedules (ADR 0030). Each schedule's next tick is a timer on
  the actor it names. A tick is delivered as an event with source `schedule`,
  once, at the tick's time; ticks missed while nothing ran are delivered as
  one, and the next is computed from now.
  """

  import Ecto.Query
  alias Bree.{Events, Repo}
  alias Bree.Extensions.{Deliveries, Extension, Router, Timer, Version}

  @doc "Sets the version's schedules' next ticks, and drops ticks of schedules it no longer has."
  def sync(%Extension{} = ext, %Version{manifest: manifest}) do
    now = Bree.Clock.now()
    schedules = manifest["schedules"] || []
    ids = Enum.map(schedules, & &1["id"])

    Repo.delete_all(
      from t in Timer,
        where: t.extension_id == ^ext.id and t.kind == "schedule" and t.name not in ^ids
    )

    for s <- schedules do
      actor =
        Router.actor_for(ext.id, s["actor_type"], s["key"]) ||
          Router.create_actor(ext, s["actor_type"], s["key"])

      Deliveries.put_timer(actor, "schedule", s["id"], next_at(s, now), now)
    end

    :ok
  end

  @doc """
  Delivers a tick to the schedule's live actor, starting one when the last
  is done, and sets the next tick on it. Called with the timer already
  deleted, in its transaction.
  """
  def fire(%Timer{} = timer) do
    with %Extension{active_version_id: vid} = ext when vid != nil <-
           Repo.get(Extension, timer.extension_id),
         %Version{manifest: manifest} <- Repo.get(Version, vid),
         %{} = s <- Enum.find(manifest["schedules"] || [], &(&1["id"] == timer.name)) do
      at = DateTime.to_iso8601(timer.fire_at)

      actor =
        Router.actor_for(ext.id, s["actor_type"], s["key"]) ||
          Router.create_actor(ext, s["actor_type"], s["key"])

      Router.insert_delivery(actor, %{
        kind: "schedule",
        dedupe: "schedule:#{timer.name}:#{at}",
        subscription: "schedule:" <> timer.name,
        payload: %{
          "event" =>
            Events.synthetic("schedule", timer.name, %{"schedule" => timer.name, "at" => at},
              at: timer.fire_at
            )
        }
      })

      Deliveries.wake(actor)
      now = Bree.Clock.now()
      Deliveries.put_timer(actor, "schedule", s["id"], next_at(s, now), now)
    end

    :ok
  end

  @doc "The schedule's next tick after `now`."
  def next_at(%{"cron" => cron, "timezone" => tz}, now) do
    {:ok, expr} = Oban.Cron.Expression.parse(cron)

    local =
      DateTime.shift_zone!(now, tz)
      |> DateTime.add(60, :second)
      |> Map.put(:second, 0)
      |> Map.put(:microsecond, {0, 6})

    Oban.Cron.Expression.next_at(expr, local) |> DateTime.shift_zone!("Etc/UTC")
  end
end
