defmodule Bree.Extensions.Router do
  @moduledoc """
  Routes an organization's events to its extensions' workflow instances (ADR 0030), in
  `seq` order. One router runs per organization at a time: each batch takes a
  transaction-scoped advisory lock, reads past the stream's routed cursor,
  writes deliveries, consumes waits and moves the cursor, all in one
  transaction. Anything that registers a wait or claims a key catches up
  under the same lock, so no event falls between the two.
  """

  require Logger
  import Ecto.Query
  alias Bree.Repo
  alias Bree.Events
  alias Bree.Events.Event

  alias Bree.Extensions.{
    WorkflowInstance,
    Conditions,
    Deliveries,
    Delivery,
    Extension,
    Subscription,
    Version,
    Wait
  }

  @batch 200
  @lock_namespace 30_030

  @doc "Routes every event of the organization that isn't routed yet."
  def route(org_id) do
    Repo.with_org(org_id, fn -> loop(org_id) end)
  end

  defp loop(org_id) do
    {:ok, more?} =
      Repo.transact(fn ->
        {more?, woken} = batch(org_id)
        Enum.each(woken, &Deliveries.wake_id(org_id, &1))
        {:ok, more?}
      end)

    if more?, do: loop(org_id), else: :ok
  end

  @doc "Takes the organization's router lock for the rest of the transaction."
  def lock!(org_id) do
    Repo.query!("SELECT pg_advisory_xact_lock($1, hashtext($2))", [@lock_namespace, org_id])
    :ok
  end

  @doc "How far the organization's stream is routed, read under the router lock."
  def routed_seq(org_id) do
    Repo.one(
      from s in "event_streams",
        where: s.org_id == type(^org_id, :binary_id),
        select: s.routed_seq
    ) || 0
  end

  defp batch(org_id) do
    lock!(org_id)
    routed = routed_seq(org_id)

    events =
      Repo.all(
        from e in Event,
          where: e.org_id == ^org_id and e.seq > ^routed,
          order_by: e.seq,
          limit: @batch
      )

    case events do
      [] ->
        {false, []}

      events ->
        ctx = context(org_id)
        woken = Enum.flat_map(events, &route_event(&1, ctx)) |> Enum.uniq()

        Repo.query!("UPDATE event_streams SET routed_seq = $2 WHERE org_id = $1", [
          Ecto.UUID.dump!(org_id),
          List.last(events).seq
        ])

        {length(events) == @batch, woken}
    end
  end

  # The installed extensions and their subscriptions, bucketed by source and type.
  defp context(org_id) do
    extensions =
      Repo.all(
        from e in Extension,
          join: v in Version,
          on: v.id == e.active_version_id,
          where: e.org_id == ^org_id,
          select: {e, v}
      )
      |> Map.new(fn {e, v} -> {e.id, %{extension: e, permissions: v.permissions}} end)

    active = Map.new(extensions, fn {id, %{extension: e}} -> {id, e.active_version_id} end)

    subscriptions =
      Repo.all(from s in Subscription, where: s.org_id == ^org_id)
      |> Enum.filter(&(active[&1.extension_id] == &1.version_id))
      |> Enum.group_by(&{&1.source, &1.type})

    %{org_id: org_id, extensions: extensions, subscriptions: subscriptions, wait_paths: %{}}
  end

  defp route_event(%Event{} = event, ctx) do
    map = Events.to_protocol(event)

    static =
      ctx.subscriptions
      |> Map.get({event.source, event.type}, [])
      |> Enum.flat_map(&route_subscription(&1, event, map, ctx))

    woken = static ++ route_waits(event, map, ctx)
    Bree.Extensions.Feed.routed(event, length(Enum.uniq(woken)))
    woken
  end

  defp route_subscription(%Subscription{} = sub, event, map, ctx) do
    %{extension: ext, permissions: perms} = ctx.extensions[sub.extension_id]

    if action?(sub.actions, event.action) and connector?(sub.connector, ext, event) and
         visible?(perms, event, ext) and Conditions.met?(sub.where, map, ext.name) do
      for key <- Conditions.keys(sub.key, map),
          instance = target(ext, sub, key, event),
          instance != nil do
        insert_delivery(instance, %{
          kind: "event",
          dedupe: "event:#{event.id}:#{sub.subscription}",
          event_id: event.id,
          event_seq: event.seq,
          subscription: sub.subscription
        })

        instance.id
      end
    else
      []
    end
  end

  defp action?(nil, _), do: true
  defp action?(actions, action), do: action in actions

  defp connector?(nil, _ext, _event), do: true
  defp connector?(name, ext, event), do: event.connector == ext.name <> "/" <> name

  @doc """
  Whether an extension with these permissions may see the event: it must be
  granted the event's resources. An event with none is seen only by an
  extension granted every repository, except its own connectors' events.
  """
  def visible?(perms, %Event{} = event, %Extension{} = ext) do
    cond do
      event.source == "connector" ->
        is_binary(event.connector) and String.starts_with?(event.connector, ext.name <> "/")

      event.source == "slack" ->
        get_in(event.resources, ["thread", "extension"]) == ext.name or
          (event.channel != nil and
             (event.channel in perms["slack"]["listen"] or
                event.channel in perms["slack"]["route"]))

      repo = get_in(event.resources, ["repository", "path"]) ->
        perms["repositories"] == "all" or repo in perms["repositories"]

      true ->
        perms["repositories"] == "all"
    end
  end

  # The workflow instance the key names, or a new one for a starter the event may start.
  defp target(ext, sub, key, event) do
    case instance_for(ext.id, sub.workflow_instance_type, key) do
      %WorkflowInstance{} = instance ->
        instance

      nil ->
        if sub.start and starter_allowed?(sub, event),
          do: create_instance(ext, sub.workflow_instance_type, key),
          else: nil
    end
  end

  @doc "The live workflow instance holding `key` for the extension and workflow instance type."
  def instance_for(extension_id, type, key) do
    Repo.one(
      from k in "extension_workflow_instance_keys",
        join: a in WorkflowInstance,
        on: a.id == k.workflow_instance_id,
        where:
          k.extension_id == type(^extension_id, :binary_id) and k.workflow_instance_type == ^type and
            k.key == ^key and a.status != "done",
        select: a
    )
  end

  defp starter_allowed?(%Subscription{non_members: true}, _event), do: true

  defp starter_allowed?(_sub, %Event{causation: causation}) do
    case causation["principal"] do
      %{"member" => true} -> true
      %{"kind" => kind} when kind in ["bree", "extension"] -> true
      _ -> false
    end
  end

  @doc """
  Creates a workflow instance holding `key`, not yet accepted by its first handler. When
  another transaction claimed the key first, its workflow instance is returned instead.
  Returns nil when the extension is at its limits (`Bree.Extensions.Limits`), unless
  `limit: false` (a schedule's single workflow instance).
  """
  def create_instance(%Extension{} = ext, type, key, opts \\ []) do
    case opts[:limit] != false && Bree.Extensions.Limits.refusal(ext) do
      reason when is_binary(reason) ->
        Bree.Extensions.Limits.refused(ext, type, key, reason)
        nil

      _ ->
        insert_instance(ext, type, key)
    end
  end

  defp insert_instance(ext, type, key) do
    instance =
      Repo.insert!(%WorkflowInstance{
        org_id: ext.org_id,
        extension_id: ext.id,
        type: type,
        key: key,
        status: "active",
        created: false,
        last_delivery_at: Bree.Clock.now()
      })

    {n, _} =
      Repo.insert_all(
        "extension_workflow_instance_keys",
        [
          %{
            org_id: Ecto.UUID.dump!(ext.org_id),
            extension_id: Ecto.UUID.dump!(ext.id),
            workflow_instance_type: type,
            key: key,
            workflow_instance_id: Ecto.UUID.dump!(instance.id)
          }
        ],
        on_conflict: :nothing
      )

    if n == 1 do
      instance
    else
      Repo.delete!(instance)
      instance_for(ext.id, type, key)
    end
  end

  defp route_waits(%Event{} = event, map, ctx) do
    paths =
      Repo.all(
        from w in Wait,
          where: w.org_id == ^ctx.org_id and w.source == ^event.source and w.type == ^event.type,
          distinct: true,
          select: w.match_path
      )

    values =
      paths
      |> Enum.flat_map(&Conditions.values(map, &1))
      |> Enum.filter(&(is_binary(&1) or is_number(&1) or is_boolean(&1)))
      |> Enum.map(&correlation/1)
      |> Enum.uniq()

    if values == [] do
      []
    else
      Repo.all(
        from w in Wait,
          where:
            w.org_id == ^ctx.org_id and w.source == ^event.source and w.type == ^event.type and
              w.match_value in ^values and w.from_seq < ^event.seq,
          order_by: w.inserted_at
      )
      |> Enum.flat_map(fn wait ->
        case ctx.extensions[wait.extension_id] do
          %{extension: ext, permissions: perms} ->
            if wait_met?(wait, event, map, ext) and visible?(perms, event, ext),
              do: consume_wait(wait, event),
              else: []

          nil ->
            []
        end
      end)
    end
  end

  @doc "Whether the event satisfies the wait."
  def wait_met?(%Wait{} = wait, %Event{} = event, map, %Extension{} = ext) do
    action?(wait.actions, event.action) and connector?(wait.connector, ext, event) and
      Conditions.met?(wait.match, map, ext.name) and Conditions.met?(wait.where, map, ext.name)
  end

  @doc """
  Consumes a wait for the event: the wait and its deadline go, and the workflow instance
  gets a delivery. Returns the workflow instance's id in a list, or `[]` when another
  transaction consumed or expired the wait first.
  """
  def consume_wait(%Wait{} = wait, %Event{} = event) do
    {n, _} = Repo.delete_all(from w in Wait, where: w.id == ^wait.id)

    if n == 1 do
      Repo.delete_all(
        from t in Bree.Extensions.Timer,
          where:
            t.workflow_instance_id == ^wait.workflow_instance_id and t.kind == "deadline" and
              t.name == ^wait.name
      )

      insert_delivery(
        %{id: wait.workflow_instance_id, org_id: wait.org_id, extension_id: wait.extension_id},
        %{
          kind: "wait",
          dedupe: "wait:#{wait.id}",
          event_id: event.id,
          event_seq: event.seq,
          wait: wait.name
        }
      )

      [wait.workflow_instance_id]
    else
      []
    end
  end

  @doc "A correlation value as waits store it."
  def correlation(v) when is_binary(v), do: v
  def correlation(v), do: Jason.encode!(v)

  @parked_queue 1000

  @doc "Inserts a pending delivery for a workflow instance, once per `dedupe`. A parked workflow instance's queue is bounded."
  def insert_delivery(%WorkflowInstance{status: "parked"} = instance, attrs) do
    queued =
      Repo.aggregate(
        from(d in Delivery,
          where: d.workflow_instance_id == ^instance.id and d.status == "pending"
        ),
        :count
      )

    if queued >= @parked_queue do
      Logger.error(
        "extension workflow instance is parked with #{queued} deliveries waiting; this one is dropped",
        org_id: instance.org_id,
        workflow_instance: instance.id
      )

      :ok
    else
      insert(instance, attrs)
    end
  end

  def insert_delivery(instance, attrs), do: insert(instance, attrs)

  defp insert(instance, attrs) do
    now = Bree.Clock.now()

    {inserted, _} =
      Repo.insert_all(
        Delivery,
        [
          Map.merge(
            %{
              id: UUIDv7.generate(),
              org_id: instance.org_id,
              extension_id: instance.extension_id,
              workflow_instance_id: instance.id,
              status: "pending",
              attempts: 0,
              available_at: now,
              inserted_at: now,
              updated_at: now
            },
            attrs
          )
        ],
        on_conflict: :nothing,
        conflict_target: [:workflow_instance_id, :dedupe]
      )

    if inserted > 0, do: Bree.Extensions.Feed.queued(instance, attrs)
    :ok
  end

  @doc """
  The earliest event after `from_seq` that's already routed and meets the
  wait, for a wait being registered: it would otherwise never be seen. Call
  under the router lock.
  """
  def catch_up_wait(%Wait{} = wait, %Extension{} = ext, perms) do
    routed = routed_seq(wait.org_id)

    find_routed(wait.org_id, wait.from_seq, routed, [wait.source], [wait.type], fn event ->
      map = Events.to_protocol(event)

      correlation_present?(wait, map) and wait_met?(wait, event, map, ext) and
        visible?(perms, event, ext)
    end)
  end

  @page 500

  # The first routed event after `after_seq` of the sources and types that `fun` accepts, a page at a time.
  defp find_routed(org_id, after_seq, routed, sources, types, fun) do
    if after_seq >= routed do
      nil
    else
      page =
        Repo.all(
          from e in Event,
            where:
              e.org_id == ^org_id and e.source in ^sources and e.type in ^types and
                e.seq > ^after_seq and e.seq <= ^routed,
            order_by: e.seq,
            limit: @page
        )

      case {Enum.find(page, fun), page} do
        {nil, []} -> nil
        {nil, _} -> find_routed(org_id, List.last(page).seq, routed, sources, types, fun)
        {event, _} -> event
      end
    end
  end

  defp each_routed(org_id, after_seq, routed, sources, types, fun) do
    if after_seq < routed do
      page =
        Repo.all(
          from e in Event,
            where:
              e.org_id == ^org_id and e.source in ^sources and e.type in ^types and
                e.seq > ^after_seq and e.seq <= ^routed,
            order_by: e.seq,
            limit: @page
        )

      Enum.each(page, fun)

      if length(page) == @page,
        do: each_routed(org_id, List.last(page).seq, routed, sources, types, fun)
    end

    :ok
  end

  defp correlation_present?(wait, map) do
    map |> Conditions.values(wait.match_path) |> Enum.any?(&(correlation(&1) == wait.match_value))
  end

  @doc """
  Deliveries for events after `from_seq`, already routed, that the workflow instance
  would have received had it held `key` then: for a key being claimed. Call
  under the router lock.
  """
  def catch_up_key(%WorkflowInstance{} = instance, %Extension{} = ext, perms, key, from_seq) do
    routed = routed_seq(instance.org_id)

    subs =
      Repo.all(
        from s in Subscription,
          where:
            s.extension_id == ^ext.id and s.workflow_instance_type == ^instance.type and
              s.version_id == ^ext.active_version_id
      )

    if subs != [] do
      sources = subs |> Enum.map(& &1.source) |> Enum.uniq()
      types = subs |> Enum.map(& &1.type) |> Enum.uniq()

      each_routed(instance.org_id, from_seq, routed, sources, types, fn event ->
        map = Events.to_protocol(event)

        for sub <- subs,
            sub.source == event.source and sub.type == event.type,
            action?(sub.actions, event.action),
            connector?(sub.connector, ext, event),
            visible?(perms, event, ext),
            Conditions.met?(sub.where, map, ext.name),
            key in Conditions.keys(sub.key, map) do
          insert_delivery(instance, %{
            kind: "event",
            dedupe: "event:#{event.id}:#{sub.subscription}",
            event_id: event.id,
            event_seq: event.seq,
            subscription: sub.subscription
          })
        end
      end)
    end

    :ok
  end
end
