defmodule Bree.Extensions.Idle do
  @moduledoc """
  Idle workflow instances (ADR 0034). A workflow instance with nothing to
  wait for (no pending delivery, wait or timer, no live lease) that isn't
  parked is idle from its last delivery. Once it has been idle for its
  period (its type's declared `idle_expiry_days`, or the organization's
  default), it gets one final delivery, `idle`; unless its handler leaves a
  wait or a timer, or something else was queued meanwhile, it's then done.

  The sweep runs every minute on one node. Each offer locks the workflow
  instance's row, decides again, and queues the delivery under a dedupe of
  its last delivery's time, so it's queued once however many sweeps see it.
  """

  require Logger
  import Ecto.Query
  alias Bree.{Audit, Events, Repo, Scope}
  alias Bree.Extensions.{Delivery, Deliveries, Extension, Manifest, Router, Timer, Version}
  alias Bree.Extensions.{Wait, WorkflowInstance}

  @batch 500

  @doc "Workflow instances that are idle at `now`, of every type and period."
  def idle_query(now) do
    from a in WorkflowInstance,
      as: :a,
      where:
        a.status == "active" and a.created == true and
          (is_nil(a.lease_expires_at) or a.lease_expires_at < ^now),
      where:
        not exists(
          from d in Delivery,
            where: d.workflow_instance_id == parent_as(:a).id and d.status == "pending"
        ),
      where: not exists(from w in Wait, where: w.workflow_instance_id == parent_as(:a).id),
      where: not exists(from t in Timer, where: t.workflow_instance_id == parent_as(:a).id)
  end

  @doc "Each workflow instance type's idle period in days, the organization's default for the rest."
  def periods(%Version{manifest: manifest}, default) do
    declared = Manifest.idle_expiry(manifest)

    for %{"type" => type} <- manifest["workflow_instances"] || [] do
      %{
        workflow_instance_type: type,
        days: declared[type] || default,
        declared: Map.has_key?(declared, type)
      }
    end
  end

  @doc "Offers every workflow instance idle past its period its final delivery."
  def sweep do
    now = Bree.Clock.now()

    Repo.system(fn ->
      Repo.all(
        from e in Extension,
          where: e.status == "active" and not is_nil(e.active_version_id),
          select: {e.org_id, e.id}
      )
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.each(fn {org_id, ids} ->
      try do
        Repo.with_org(org_id, fn -> Enum.each(ids, &sweep_extension(&1, now)) end)
      rescue
        e ->
          Logger.error("idle workflow instance sweep failed: " <> Exception.message(e),
            org_id: org_id
          )
      end
    end)
  end

  defp sweep_extension(extension_id, now) do
    with %Extension{status: "active"} = ext <- Repo.get(Extension, extension_id),
         %Version{} = version <- Bree.Extensions.active_version(ext) do
      default = Bree.Extensions.settings_in_effect(ext.org_id).idle_expiry_days
      periods = periods(version, default)

      ext
      |> due(periods, default, now)
      |> Enum.each(&offer(&1, ext, periods, default, now))
    end
  end

  defp due(ext, periods, default, now) do
    types = Enum.map(periods, & &1.workflow_instance_type)
    days = Enum.map(periods, & &1.days)

    Repo.all(
      from a in idle_query(now),
        left_join:
          p in fragment(
            "SELECT * FROM unnest(?::text[], ?::int[]) AS p(type, days)",
            ^types,
            ^days
          ),
        on: p.type == a.type,
        where: a.extension_id == ^ext.id,
        where:
          a.last_delivery_at <
            fragment(
              "?::timestamp - make_interval(days => COALESCE(?, ?))",
              ^now,
              p.days,
              ^default
            ),
        order_by: a.last_delivery_at,
        limit: @batch,
        select: a.id
    )
  end

  defp offer(id, ext, periods, default, now) do
    {:ok, offered} =
      Repo.transact(fn ->
        Repo.one(from a in WorkflowInstance, where: a.id == ^id, lock: "FOR NO KEY UPDATE")

        # Decided again under the row lock, with a fresh snapshot.
        case Repo.one(from a in idle_query(now), where: a.id == ^id) do
          nil ->
            {:ok, nil}

          instance ->
            days = period(periods, instance.type, default)

            if DateTime.compare(instance.last_delivery_at, DateTime.add(now, -days, :day)) == :lt do
              Router.insert_delivery(instance, %{
                kind: "idle",
                dedupe: "idle:#{DateTime.to_unix(instance.last_delivery_at, :microsecond)}",
                payload: %{
                  "event" =>
                    Events.synthetic(
                      "bree",
                      "workflow_instance.idle",
                      %{
                        "idle_since" => DateTime.to_iso8601(instance.last_delivery_at),
                        "idle_days" => days
                      },
                      at: now
                    )
                }
              })

              {:ok, {instance, days}}
            else
              {:ok, nil}
            end
        end
      end)

    with {instance, days} <- offered do
      Logger.info("extension workflow instance idle for #{days} days; final delivery queued",
        org_id: instance.org_id,
        extension: ext.name,
        workflow_instance: instance.id,
        key: instance.key
      )

      Deliveries.wake(instance)
    end
  end

  defp period(periods, type, default) do
    case Enum.find(periods, &(&1.workflow_instance_type == type)) do
      %{days: days} -> days
      nil -> default
    end
  end

  @doc "Records that an idle workflow instance ended after its final delivery. In the delivery's transaction."
  def expired(%WorkflowInstance{} = instance, lease) do
    Audit.record!(instance.org_id, "extension.workflow_instance_expired",
      principal_id: bree_principal(instance.org_id),
      subject: instance,
      data: %{
        extension: lease.extension.name,
        type: instance.type,
        key: instance.key,
        idle_since: instance.last_delivery_at,
        delivery: lease.delivery.id
      }
    )

    Logger.info("extension workflow instance expired after its idle delivery",
      org_id: instance.org_id,
      extension: lease.extension.name,
      workflow_instance: instance.id,
      key: instance.key,
      delivery: lease.delivery.id
    )
  end

  @doc "The extension's workflow instance that has been idle longest, or nil."
  def oldest(%Extension{id: id}, now \\ Bree.Clock.now()) do
    Repo.one(
      from a in idle_query(now),
        where: a.extension_id == ^id,
        order_by: a.last_delivery_at,
        limit: 1
    )
  end

  @min_prune_seconds 3600

  @doc """
  For an owner: marks every workflow instance of the extension idle for more
  than `idle_over_seconds` done, without a final delivery. Returns
  `{:ok, count}`.
  """
  def prune(scope, name, idle_over_seconds)

  def prune(%Scope{org: org, principal: %{role: "owner"} = owner}, name, seconds)
      when is_integer(seconds) and seconds >= @min_prune_seconds do
    case Repo.get_by(Extension, org_id: org.id, name: name) do
      nil ->
        {:error, :not_found}

      ext ->
        now = Bree.Clock.now()
        cutoff = DateTime.add(now, -seconds, :second)
        count = prune_batches(ext, owner, cutoff, now, seconds, 0)

        Logger.info("extension idle workflow instances pruned: #{count}",
          org_id: org.id,
          extension: ext.name,
          principal_id: owner.id
        )

        {:ok, count}
    end
  end

  def prune(%Scope{principal: %{role: "owner"}}, _name, _seconds),
    do: {:error, "idle_over_seconds must be a whole number of at least #{@min_prune_seconds}"}

  def prune(_scope, _name, _seconds), do: {:error, :not_an_owner}

  defp prune_batches(ext, owner, cutoff, now, seconds, total) do
    ids =
      Repo.all(
        from a in idle_query(now),
          where: a.extension_id == ^ext.id and a.last_delivery_at < ^cutoff,
          order_by: a.last_delivery_at,
          limit: @batch,
          select: a.id
      )

    {:ok, ended} =
      Repo.transact(fn ->
        ended = Enum.filter(ids, &prune_one(&1, cutoff, now))

        if ended != [] do
          Audit.record!(ext.org_id, "extension.workflow_instances_pruned",
            principal_id: owner.id,
            subject: ext,
            data: %{count: length(ended), idle_over_seconds: seconds, workflow_instances: ended}
          )
        end

        {:ok, ended}
      end)

    total = total + length(ended)

    if length(ids) == @batch,
      do: prune_batches(ext, owner, cutoff, now, seconds, total),
      else: total
  end

  defp prune_one(id, cutoff, now) do
    Repo.one(from a in WorkflowInstance, where: a.id == ^id, lock: "FOR NO KEY UPDATE")

    case Repo.one(from a in idle_query(now), where: a.id == ^id and a.last_delivery_at < ^cutoff) do
      nil ->
        false

      instance ->
        Repo.delete_all(
          from k in "extension_workflow_instance_keys",
            where: k.workflow_instance_id == type(^instance.id, :binary_id)
        )

        Repo.update!(Ecto.Changeset.change(instance, status: "done", done_at: now))
        true
    end
  end

  defp bree_principal(org_id) do
    Repo.one(
      from p in Bree.Accounts.Principal,
        where: p.org_id == ^org_id and p.kind == "bree",
        select: p.id
    )
  end
end
