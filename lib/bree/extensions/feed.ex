defmodule Bree.Extensions.Feed do
  @moduledoc """
  Extensions on the activity feed (`Bree.Activity`): events routed to workflow instances,
  deliveries and the calls they make, and each extension's lifecycle (versions
  registered, owners asked to approve them or why none could be, approved,
  live; workflow instances parked and unparked; pauses).
  """

  import Ecto.Query
  alias Bree.Activity
  alias Bree.Accounts.Principal
  alias Bree.Extensions.{WorkflowInstance, Extension, Version}
  alias Bree.Repo

  @doc "An event the router sent to `count` workflow instances."
  def routed(_event, 0), do: :ok

  def routed(event, count) do
    Activity.publish(event.org_id, "extension.event", %{
      seq: event.seq,
      source: event.source,
      type: event.type,
      action: event.action,
      workflow_instances: count
    })
  end

  @doc "A delivery queued for a workflow instance."
  def queued(instance, attrs) do
    Activity.publish(instance.org_id, "extension.queued", %{
      extension_id: instance.extension_id,
      workflow_instance_id: instance.id,
      workflow_instance_key: Map.get(instance, :key),
      workflow_instance_type: Map.get(instance, :type),
      kind: attrs[:kind],
      seq: attrs[:event_seq],
      name: attrs[:subscription] || attrs[:wait] || attrs[:timer]
    })
  end

  @doc "A delivery handed to the extension's worker."
  def started(lease) do
    d = lease.delivery

    Activity.publish(d.org_id, "extension.delivery", %{
      phase: "started",
      delivery_id: d.id,
      attempt: d.attempts,
      extension_id: lease.extension.id,
      extension: lease.extension.name,
      workflow_instance_id: lease.instance.id,
      workflow_instance_key: lease.instance.key,
      workflow_instance_type: lease.instance.type,
      kind: d.kind,
      seq: d.event_seq,
      name: d.subscription || d.wait || d.timer,
      event: event_type(d.event_id)
    })
  end

  @doc """
  How a delivery ended: `done` (with what the handler returned), `retry`,
  `parked` or `stale`.
  """
  def finished(lease, phase, elapsed_ms, extra \\ %{}) do
    d = lease.delivery

    Activity.publish(
      d.org_id,
      "extension.delivery",
      Map.merge(
        %{
          phase: phase,
          delivery_id: d.id,
          attempt: d.attempts,
          extension_id: lease.extension.id,
          extension: lease.extension.name,
          workflow_instance_id: lease.instance.id,
          workflow_instance_key: lease.instance.key,
          workflow_instance_type: lease.instance.type,
          kind: d.kind,
          ms: elapsed_ms
        },
        extra
      )
    )
  end

  @doc "A call an extension made, and the core's answer, with its delivery's attempt."
  def call(ctx, action, args, result) do
    {ok, code} =
      case result do
        {:ok, _} -> {true, nil}
        {:error, code, _} -> {false, code}
        {:error, code, _, _} -> {false, code}
      end

    Activity.publish(ctx.org_id, "extension.call", %{
      extension_id: ctx.extension.id,
      extension: ctx.extension.name,
      workflow_instance_id: ctx.instance && ctx.instance.id,
      workflow_instance_key: ctx.instance && ctx.instance.key,
      delivery_id: ctx.delivery_id,
      attempt: ctx.delivery && ctx.delivery.attempts,
      action: action,
      detail: detail(action, args),
      ok: ok,
      code: code
    })
  end

  @lifecycle ~w(registered approval_requested approval_undelivered approved declined merged_live
                deployed paused resumed workflow_instance_parked workflow_instance_unparked hosting_configured
                hosting_disabled worker_failed worker_replaced workflow_instance_expired
                workflow_instances_pruned limit_warning limit_reached limits_changed settings_changed)

  @doc "An extension's audited change, for the ones worth watching."
  def audited(org_id, "extension." <> action, subject, opts) when action in @lifecycle do
    Activity.publish(
      org_id,
      "extension.lifecycle",
      Map.merge(subject_attrs(subject), %{
        action: action,
        outcome: opts[:outcome] || "ok",
        by: principal_name(opts[:principal_id]),
        reason: reason(opts[:data]),
        asked: opts[:data][:asked]
      })
    )
  end

  def audited(_org_id, _action, _subject, _opts), do: :ok

  @doc "A version that became its extension's live one."
  def live(%Extension{} = e, %Version{} = v) do
    Activity.publish(e.org_id, "extension.live", %{
      extension_id: e.id,
      extension: e.name,
      version_id: v.id,
      digest: short(v.digest),
      origin: v.origin
    })
  end

  @doc """
  An organization's extensions for the activity page's first view: each with
  its live and waiting versions and what it holds against its ceilings
  (`Bree.Extensions.usage/1`), its workflow instances changed since `since`,
  and recent deliveries.
  """
  def snapshot(org_id, since) do
    naive = DateTime.to_naive(since)

    extensions =
      Repo.all(
        from e in Extension,
          left_join: v in Version,
          on: v.id == e.active_version_id,
          where: e.org_id == ^org_id,
          order_by: e.name,
          select: %{
            id: e.id,
            name: e.name,
            status: e.status,
            paused_reason: e.paused_reason,
            digest: v.digest,
            origin: v.origin
          }
      )

    pending =
      Repo.all(
        from v in Version,
          where: v.org_id == ^org_id and v.status == "pending",
          select:
            {v.extension_id, %{id: v.id, digest: v.digest, approval_error: v.approval_error}}
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    instances =
      Repo.all(
        from a in WorkflowInstance,
          where:
            a.org_id == ^org_id and
              (a.updated_at > ^naive or a.status == "parked" or not is_nil(a.lease_delivery_id)),
          order_by: [desc: a.updated_at],
          limit: 80,
          select: %{
            id: a.id,
            extension_id: a.extension_id,
            type: a.type,
            key: a.key,
            status: a.status,
            parked_reason: a.parked_reason,
            busy: not is_nil(a.lease_delivery_id),
            updated_at: a.updated_at
          }
      )

    ids = Enum.map(instances, & &1.id)

    waits =
      Repo.all(
        from w in Bree.Extensions.Wait,
          where: w.workflow_instance_id in ^ids,
          select: {w.workflow_instance_id, %{name: w.name, deadline_at: w.deadline_at}}
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    timers =
      Repo.all(
        from t in Bree.Extensions.Timer,
          where: t.workflow_instance_id in ^ids,
          select: {t.workflow_instance_id, %{name: t.name, kind: t.kind, fire_at: t.fire_at}}
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    deliveries =
      Repo.all(
        from d in Bree.Extensions.Delivery,
          join: a in WorkflowInstance,
          on: a.id == d.workflow_instance_id,
          left_join: ev in Bree.Events.Event,
          on: ev.id == d.event_id,
          where: d.org_id == ^org_id and d.updated_at > ^naive,
          order_by: [desc: d.updated_at],
          limit: 80,
          select: %{
            id: d.id,
            extension_id: d.extension_id,
            workflow_instance_id: d.workflow_instance_id,
            workflow_instance_key: a.key,
            kind: d.kind,
            name: coalesce(d.subscription, coalesce(d.wait, d.timer)),
            seq: d.event_seq,
            source: ev.source,
            type: ev.type,
            action: ev.action,
            status: d.status,
            attempts: d.attempts,
            next_at: d.available_at,
            error: d.last_error,
            summary: d.summary,
            started_at: d.started_at,
            finished_at: d.finished_at
          }
      )

    %{
      extensions:
        Enum.map(extensions, fn e ->
          e
          |> Map.put(:digest, short(e.digest))
          |> Map.put(:pending, Enum.map(pending[e.id] || [], &%{&1 | digest: short(&1.digest)}))
          |> Map.put(:usage, Bree.Extensions.usage(Repo.get!(Extension, e.id)))
        end),
      workflow_instances:
        Enum.map(instances, fn a ->
          a |> Map.put(:waits, waits[a.id] || []) |> Map.put(:timers, timers[a.id] || [])
        end),
      deliveries: deliveries
    }
  end

  defp subject_attrs(%Extension{} = e), do: %{extension_id: e.id, extension: e.name}

  defp subject_attrs(%Version{} = v),
    do: %{
      extension_id: v.extension_id,
      extension: extension_name(v.extension_id),
      version_id: v.id,
      digest: short(v.digest),
      status: v.status
    }

  defp subject_attrs(%WorkflowInstance{} = a),
    do: %{
      extension_id: a.extension_id,
      extension: extension_name(a.extension_id),
      workflow_instance_id: a.id,
      workflow_instance_key: a.key,
      workflow_instance_type: a.type
    }

  defp subject_attrs(%{__struct__: mod} = s),
    do: %{subject: mod |> Module.split() |> List.last(), subject_id: Map.get(s, :id)}

  defp subject_attrs(_), do: %{}

  defp extension_name(id),
    do: Repo.one(from e in Extension, where: e.id == ^id, select: e.name)

  defp principal_name(nil), do: nil

  defp principal_name(id),
    do: Repo.one(from p in Principal, where: p.id == ^id, select: coalesce(p.name, p.handle))

  defp event_type(nil), do: nil

  defp event_type(id) do
    case Repo.one(
           from e in Bree.Events.Event,
             where: e.id == ^id,
             select: %{source: e.source, type: e.type, action: e.action}
         ) do
      nil -> nil
      %{action: nil} = e -> "#{e.source} #{e.type}"
      e -> "#{e.source} #{e.type}.#{e.action}"
    end
  end

  defp reason(%{} = data),
    do: (data[:reason] || data[:error] || data["reason"] || data["error"]) |> clip(300)

  defp reason(_), do: nil

  # What a call was about, without bodies, query strings or message text.
  defp detail(action, args) when action in ["github.request", "http.request"] do
    method = String.upcase(args["method"] || "GET")

    target =
      case args["url"] do
        url when is_binary(url) ->
          u = URI.parse(url)
          (u.host || "") <> (u.path || "")

        _ ->
          args["path"] |> to_string() |> String.split("?") |> hd()
      end

    clip("#{method} #{target}", 160)
  end

  defp detail(_action, args) do
    v = args["title"] || args["name"] || args["key"] || args["channel"] || args["task_id"]
    if is_binary(v), do: clip(v, 120)
  end

  defp clip(nil, _), do: nil
  defp clip(s, n) when is_binary(s), do: String.slice(s, 0, n)
  defp clip(s, n), do: s |> to_string() |> clip(n)

  defp short(nil), do: nil
  defp short("sha256:" <> d), do: String.slice(d, 0, 12)
  defp short(d), do: String.slice(d, 0, 12)
end
