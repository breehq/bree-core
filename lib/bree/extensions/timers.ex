defmodule Bree.Extensions.Timers do
  @moduledoc """
  Fires workflow instances' timers and waits' deadlines when their time comes, on
  `Bree.Clock`. Each firing deletes the timer first, so whichever of a
  wait's match and its deadline comes first wins, and a timer fires once.
  """

  require Logger
  import Ecto.Query
  alias Bree.{Jobs, Repo}
  alias Bree.Extensions.{Deliveries, Router, Timer, Wait}

  @doc "Makes sure due timers get fired at `at`."
  def schedule(org_id, %DateTime{} = at),
    do: Jobs.enqueue(Bree.Jobs.ExtensionTimers.at(org_id, at))

  @doc "Fires every due timer of the organization. Returns how many fired."
  def fire_due(org_id) do
    Repo.with_org(org_id, fn ->
      now = Bree.Clock.now()

      Repo.all(
        from t in Timer,
          where: t.org_id == ^org_id and t.fire_at <= ^now,
          order_by: t.fire_at,
          limit: 1000
      )
      |> Enum.count(&fire/1)
    end)
  end

  @doc "Every organization with a timer due."
  def due_orgs do
    now = Bree.Clock.now()

    Repo.system(fn ->
      Repo.all(from t in Timer, where: t.fire_at <= ^now, distinct: true, select: t.org_id)
    end)
  end

  # A wait's deadline takes the wait first, as a match does, so the two never deadlock.
  defp fire(%Timer{kind: "deadline"} = timer) do
    {:ok, fired?} =
      Repo.transact(fn ->
        {w, _} =
          Repo.delete_all(
            from w in Wait,
              where:
                w.workflow_instance_id == ^timer.workflow_instance_id and w.name == ^timer.name
          )

        {n, _} =
          Repo.delete_all(
            from t in Timer, where: t.id == ^timer.id and t.fire_at == ^timer.fire_at
          )

        if w == 1 and n == 1 do
          deliver(timer, "wait_expired", %{wait: timer.name})
          Deliveries.wake_id(timer.org_id, timer.workflow_instance_id)
        end

        {:ok, w == 1 and n == 1}
      end)

    fired?
  end

  defp fire(%Timer{} = timer) do
    {:ok, fired?} =
      Repo.transact(fn ->
        {n, _} =
          Repo.delete_all(
            from t in Timer, where: t.id == ^timer.id and t.fire_at == ^timer.fire_at
          )

        cond do
          n == 0 ->
            {:ok, false}

          timer.kind == "schedule" ->
            Bree.Extensions.Schedules.fire(timer)
            {:ok, true}

          true ->
            deliver(timer, "timer", %{timer: timer.name})
            Deliveries.wake_id(timer.org_id, timer.workflow_instance_id)
            {:ok, true}
        end
      end)

    fired?
  end

  defp deliver(timer, kind, attrs) do
    Router.insert_delivery(
      %{id: timer.workflow_instance_id, org_id: timer.org_id, extension_id: timer.extension_id},
      Map.merge(
        %{
          kind: kind,
          dedupe: "#{kind}:#{timer.id}:#{DateTime.to_unix(timer.fire_at, :microsecond)}"
        },
        attrs
      )
      |> Map.put(:available_at, timer.fire_at)
    )
  end
end
