defmodule Bree.Extensions.Deliveries do
  @moduledoc """
  Runs an actor's deliveries, one at a time and in order (ADR 0030).

  To deliver, the core takes the actor's **lease**: a new attempt number and
  token on the actor row, with an expiry. The worker's calls during the
  delivery carry the token and are refused once the lease has moved on; its
  result is applied only while the attempt is still the actor's. A handler
  that outlives its lease changes nothing.

  A failed delivery is tried again with backoff; after its last attempt the
  actor is **parked**: later deliveries queue behind it until an owner
  retries or skips. A version whose deliveries park several actors in a short
  time is paused.
  """

  require Logger
  import Ecto.Query
  alias Bree.{Audit, Events, Jobs, Repo}
  alias Bree.Events.Event

  alias Bree.Extensions.Feed

  alias Bree.Extensions.{
    Actor,
    Delivery,
    Extension,
    Router,
    Timer,
    Version,
    Wait,
    Worker
  }

  @deadline_ms 60_000
  @grace_ms 15_000
  @max_attempts 8
  @max_state_bytes 262_144
  @max_waits 50
  @max_timers 50
  @park_breaker {5, 600}
  @runaway_count 300
  @runaway_window_s 600

  def deadline_ms, do: config(:deadline_ms, @deadline_ms)
  def max_attempts, do: config(:max_attempts, @max_attempts)

  @doc "Makes sure the actor's deliveries get run."
  def wake(%Actor{} = actor), do: wake_id(actor.org_id, actor.id)

  def wake_id(org_id, actor_id),
    do: Jobs.enqueue(Bree.Jobs.ExtensionDeliver.for(org_id, actor_id))

  @doc "Wakes every actor of the extension with something pending."
  def wake_extension(%Extension{} = e) do
    Repo.all(
      from d in Delivery,
        where: d.extension_id == ^e.id and d.status == "pending",
        distinct: true,
        select: d.actor_id
    )
    |> Enum.each(&wake_id(e.org_id, &1))
  end

  @doc """
  Runs the actor's pending deliveries until there are none it may run now.
  Returns `:ok`, or `{:snooze, seconds}` when another attempt holds the lease.
  """
  def run(org_id, actor_id) do
    Repo.with_org(org_id, fn -> loop(org_id, actor_id, 0) end)
  end

  defp loop(_org_id, _actor_id, n) when n >= 100, do: {:snooze, 1}

  defp loop(org_id, actor_id, n) do
    case lease(actor_id) do
      {:ok, lease} ->
        deliver(lease)
        loop(org_id, actor_id, n + 1)

      {:later, at} ->
        Jobs.enqueue(Bree.Jobs.ExtensionDeliver.for(org_id, actor_id, at))
        :ok

      :busy ->
        {:snooze, 2}

      :idle ->
        :ok
    end
  end

  # Takes the lease and the actor's next delivery, counting the attempt.
  defp lease(actor_id) do
    now = Bree.Clock.now()
    token = :crypto.strong_rand_bytes(32)

    if extension_busy?(actor_id, now), do: :busy, else: lease(actor_id, now, token)
  end

  @per_extension 10

  # One extension runs at most this many deliveries at once, across nodes,
  # so a slow one can't take every slot of the queue.
  defp extension_busy?(actor_id, now) do
    case Repo.one(from a in Actor, where: a.id == ^actor_id, select: a.extension_id) do
      nil ->
        false

      ext ->
        Repo.aggregate(
          from(a in Actor,
            where: a.extension_id == ^ext and a.lease_expires_at > ^now and a.id != ^actor_id
          ),
          :count
        ) >= config(:per_extension, @per_extension)
    end
  end

  defp lease(actor_id, now, token) do
    Repo.transact(fn ->
      {n, actors} =
        Repo.update_all(
          from(a in Actor,
            where:
              a.id == ^actor_id and a.status == "active" and
                (is_nil(a.lease_expires_at) or a.lease_expires_at < ^now),
            select: a
          ),
          inc: [lease_attempt: 1],
          set: [
            lease_token_hash: hash(token),
            lease_expires_at: DateTime.add(now, deadline_ms() + @grace_ms, :millisecond),
            lease_delivery_id: nil,
            lease_hops: 0
          ]
        )

      cond do
        n == 1 -> take(hd(actors), token, now)
        busy?(actor_id, now) -> {:ok, :busy}
        true -> {:ok, :idle}
      end
    end)
    |> case do
      {:ok, result} -> result
      {:error, _} = e -> raise "leasing actor #{actor_id} failed: #{inspect(e)}"
    end
  end

  defp busy?(actor_id, now) do
    Repo.exists?(
      from a in Actor,
        where: a.id == ^actor_id and a.status == "active" and a.lease_expires_at >= ^now
    )
  end

  defp take(%Actor{} = actor, token, now) do
    extension = Repo.get!(Extension, actor.extension_id)
    version = extension.active_version_id && Repo.get(Version, extension.active_version_id)

    head =
      Repo.one(
        from d in Delivery,
          where: d.actor_id == ^actor.id and d.status == "pending",
          order_by: d.position,
          limit: 1
      )

    cond do
      head == nil or extension.status != "active" or version == nil ->
        release(actor)
        {:ok, :idle}

      runaway?(actor, now) ->
        park(
          actor,
          extension,
          "it handled more than #{@runaway_count} deliveries in #{div(@runaway_window_s, 60)} minutes; a loop is likely",
          now
        )

        {:ok, :idle}

      DateTime.compare(head.available_at, now) == :gt ->
        release(actor)
        {:ok, {:later, head.available_at}}

      true ->
        head =
          Repo.update!(
            Ecto.Changeset.change(head,
              attempts: head.attempts + 1,
              started_at: now,
              version_id: version.id
            )
          )

        actor = Repo.update!(Ecto.Changeset.change(actor, lease_delivery_id: head.id))

        {:ok,
         {:ok,
          %{
            actor: actor,
            token: token,
            attempt: actor.lease_attempt,
            delivery: head,
            extension: extension,
            version: version,
            basis_seq: basis_seq(head)
          }}}
    end
  end

  defp runaway?(actor, now) do
    since = DateTime.add(now, -@runaway_window_s, :second)

    Repo.aggregate(
      from(d in Delivery,
        where: d.actor_id == ^actor.id and d.status == "done" and d.finished_at > ^since
      ),
      :count
    ) >= @runaway_count
  end

  defp park(actor, extension, reason, now) do
    Repo.update!(
      Ecto.Changeset.change(actor,
        status: "parked",
        parked_reason: reason,
        parked_at: now,
        lease_expires_at: nil,
        lease_token_hash: nil,
        lease_delivery_id: nil
      )
    )

    Audit.record!(actor.org_id, "extension.actor_parked",
      principal_id: extension.principal_id,
      subject: actor,
      outcome: "error",
      data: %{error: reason}
    )

    Logger.error("extension actor parked: #{reason}",
      org_id: actor.org_id,
      extension: extension.name,
      actor: actor.id
    )
  end

  # Waits registered while handling this delivery match events after this point.
  defp basis_seq(%Delivery{event_seq: seq}) when is_integer(seq), do: seq
  defp basis_seq(%Delivery{org_id: org_id}), do: Events.last_seq(org_id)

  defp release(%Actor{} = actor) do
    Repo.update_all(
      from(a in Actor, where: a.id == ^actor.id and a.lease_attempt == ^actor.lease_attempt),
      set: [lease_expires_at: nil, lease_token_hash: nil, lease_delivery_id: nil]
    )
  end

  defp deliver(lease) do
    meta = meta(lease)
    started = System.monotonic_time(:millisecond)
    Feed.started(lease)

    result =
      safely(fn ->
        case body(lease) do
          {:ok, body} -> Worker.handle(lease.version, body, deadline_ms())
          {:error, _} = e -> e
        end
      end)

    elapsed = System.monotonic_time(:millisecond) - started

    case result do
      {:ok, answer} ->
        case safely(fn -> apply_result(lease, answer) end) do
          :ok ->
            Logger.info("extension delivery handled in #{elapsed} ms", meta)
            Feed.finished(lease, "done", elapsed, outcome(lease.delivery.id))

          :stale ->
            Feed.finished(lease, "stale", elapsed)

            Logger.warning(
              "extension delivery's result came after its lease moved on; discarded",
              meta
            )

          {:error, message} ->
            fail(lease, message, meta, elapsed)
        end

      {:error, message} ->
        fail(lease, message, meta, elapsed)
    end
  end

  defp outcome(delivery_id) do
    case Repo.get(Delivery, delivery_id) do
      %Delivery{summary: %{} = s} ->
        %{
          calls: s["calls"],
          waits: s["waits"],
          timers: s["timers"],
          state_changed: s["state_changed"],
          done: s["done"]
        }

      _ ->
        %{}
    end
  end

  @doc "The `/handle` request for a lease."
  def body(lease) do
    %{actor: actor, delivery: d, extension: ext, version: version, token: token} = lease

    with {:ok, event} <- event_for(d, actor) do
      {:ok,
       %{
         "protocol" => 1,
         "api" => api_url(version),
         "delivery" => %{
           "id" => d.id,
           "attempt" => lease.attempt,
           "token" => Base.url_encode64(token, padding: false),
           "deadline_ms" => deadline_ms(),
           "kind" => protocol_kind(d.kind),
           "subscription" => d.subscription,
           "wait" => d.wait,
           "timer" => d.timer,
           "replay" => Bree.Extensions.Journal.any?(d.id)
         },
         "extension" => %{"id" => ext.id, "name" => ext.name, "version" => version.digest},
         "actor" => actor_map(actor, version),
         "event" => event
       }}
    end
  end

  defp protocol_kind("schedule"), do: "event"
  defp protocol_kind(kind), do: kind

  @doc "The actor as the protocol sends it."
  def actor_map(%Actor{} = actor, %Version{} = version) do
    %{
      "id" => actor.id,
      "type" => actor.type,
      "key" => actor.key,
      "keys" => keys_of(actor),
      "new" => not actor.created,
      "state" => actor.state,
      "state_version" => actor.state_version || version.manifest["state_version"],
      "written_by" => written_by(actor)
    }
  end

  defp written_by(%Actor{written_by_id: nil}), do: nil

  defp written_by(%Actor{written_by_id: id}) do
    case Repo.get(Version, id) do
      %Version{digest: d} -> d
      nil -> nil
    end
  end

  defp keys_of(%Actor{id: id}) do
    Repo.all(
      from k in "extension_actor_keys",
        where: k.actor_id == type(^id, :binary_id),
        order_by: k.key,
        select: k.key
    )
  end

  defp event_for(%Delivery{kind: kind, event_id: id}, _actor)
       when kind in ["event", "wait", "task"] do
    case Repo.get(Event, id) do
      %Event{} = e -> {:ok, Events.to_protocol(e)}
      nil -> {:error, "the event #{id} is no longer kept"}
    end
  end

  defp event_for(%Delivery{kind: "timer", timer: name, available_at: at}, _),
    do: {:ok, Events.synthetic("bree", "timer.fired", %{"timer" => name}, at: at)}

  defp event_for(%Delivery{kind: "wait_expired", wait: name, available_at: at}, _),
    do: {:ok, Events.synthetic("bree", "wait.expired", %{"wait" => name}, at: at)}

  defp event_for(%Delivery{kind: kind, payload: %{"event" => event}}, _)
       when kind in ["emitted", "schedule", "installed", "agent_run", "interaction"],
       do: {:ok, event}

  defp event_for(%Delivery{kind: kind}, _), do: {:error, "a #{kind} delivery has no event"}

  # A crash while applying is a failed attempt like any other, not a stuck lease.
  defp safely(fun) do
    fun.()
  rescue
    e -> {:error, "applying the handler's result failed: " <> Exception.message(e)}
  end

  # Applies a handler's result while the attempt is still the actor's.
  defp apply_result(lease, answer) do
    with {:ok, result} <- validate(answer, lease) do
      Repo.transact(fn ->
        case Repo.one(
               from a in Actor,
                 where: a.id == ^lease.actor.id and a.lease_attempt == ^lease.attempt,
                 lock: "FOR NO KEY UPDATE"
             ) do
          nil -> {:ok, :stale}
          actor -> {:ok, commit(actor, lease, result)}
        end
      end)
      |> case do
        {:ok, :stale} -> :stale
        {:ok, :ok} -> :ok
        {:ok, {:error, _} = e} -> e
        {:error, e} -> {:error, "applying the result failed: #{inspect(e)}"}
      end
    end
  end

  # A declined delivery is done; the actor stays unaccepted while anything else
  # waits for it (a later starter is offered as new again, a schedule keeps
  # ticking), and goes when nothing does.
  defp commit(%Actor{created: false} = actor, lease, %{decline: true} = result) do
    finish_delivery(lease, Map.put(result, :done, false), Bree.Clock.now())

    waiting? =
      Repo.exists?(from d in Delivery, where: d.actor_id == ^actor.id and d.status == "pending") or
        Repo.exists?(from t in Timer, where: t.actor_id == ^actor.id and t.kind == "schedule")

    if waiting? do
      Repo.update!(
        Ecto.Changeset.change(actor,
          lease_expires_at: nil,
          lease_token_hash: nil,
          lease_delivery_id: nil
        )
      )
    else
      Repo.delete!(actor)
    end

    Logger.info("extension declined a new actor", meta(lease))
    :ok
  end

  defp commit(%Actor{} = actor, lease, %{done: true} = result) do
    now = Bree.Clock.now()
    finish_delivery(lease, result, now)

    Repo.delete_all(
      from k in "extension_actor_keys", where: k.actor_id == type(^actor.id, :binary_id)
    )

    Repo.delete_all(from w in Wait, where: w.actor_id == ^actor.id)
    Repo.delete_all(from t in Timer, where: t.actor_id == ^actor.id and t.kind != "schedule")

    Repo.update_all(
      from(d in Delivery, where: d.actor_id == ^actor.id and d.status == "pending"),
      set: [status: "skipped", finished_at: now, last_error: "the actor was done"]
    )

    Repo.update!(
      Ecto.Changeset.change(actor,
        status: "done",
        created: true,
        done_at: now,
        state: result.state || actor.state,
        state_version: result.state_version || actor.state_version,
        written_by_id: lease.version.id,
        lease_expires_at: nil,
        lease_token_hash: nil,
        lease_delivery_id: nil
      )
    )

    :ok
  end

  defp commit(%Actor{} = actor, lease, result) do
    now = Bree.Clock.now()

    with :ok <- apply_waits(actor, lease, result, now),
         :ok <- apply_timers(actor, lease, result, now) do
      finish_delivery(lease, result, now)

      Repo.update!(
        Ecto.Changeset.change(actor,
          created: true,
          state: if(result.keep_state, do: actor.state, else: result.state),
          state_version:
            if(result.keep_state, do: actor.state_version, else: result.state_version),
          written_by_id: if(result.keep_state, do: actor.written_by_id, else: lease.version.id),
          lease_expires_at: nil,
          lease_token_hash: nil,
          lease_delivery_id: nil
        )
      )

      :ok
    else
      {:error, message} -> Repo.rollback(message)
    end
  end

  defp finish_delivery(lease, result, now) do
    Repo.update!(
      Ecto.Changeset.change(lease.delivery,
        status: "done",
        finished_at: now,
        last_error: nil,
        summary: %{
          "calls" => Bree.Extensions.Journal.count(lease.delivery.id),
          "waits" => Enum.map(result.waits, & &1["name"]),
          "timers" => Enum.map(result.timers, & &1["name"]),
          "state_changed" => not result.keep_state,
          "done" => result.done
        }
      )
    )
  end

  defp apply_waits(actor, lease, result, now) do
    names = result.cancel_waits ++ Enum.map(result.waits, & &1["name"])

    if names != [] do
      Repo.delete_all(from w in Wait, where: w.actor_id == ^actor.id and w.name in ^names)

      Repo.delete_all(
        from t in Timer,
          where: t.actor_id == ^actor.id and t.kind == "deadline" and t.name in ^names
      )
    end

    if result.waits == [] do
      :ok
    else
      existing = Repo.aggregate(from(w in Wait, where: w.actor_id == ^actor.id), :count)

      if existing + length(result.waits) > @max_waits do
        {:error, "an actor may hold at most #{@max_waits} waits"}
      else
        Router.lock!(actor.org_id)
        Enum.each(result.waits, &register_wait(actor, lease, &1, now))
        :ok
      end
    end
  end

  defp register_wait(actor, lease, w, now) do
    [{path, value} | _] = Enum.sort(w["match"])

    wait = %Wait{
      id: UUIDv7.generate(),
      org_id: actor.org_id,
      extension_id: actor.extension_id,
      actor_id: actor.id,
      name: w["name"],
      source: w["source"],
      type: w["type"],
      actions: w["actions"],
      connector: w["connector"],
      match_path: path,
      match_value: Router.correlation(value),
      match: w["match"],
      where: w["where"] || %{},
      from_seq: lease.basis_seq,
      deadline_at: w["deadline"]
    }

    case Router.catch_up_wait(wait, lease.extension, lease.version.permissions) do
      %Event{} = event ->
        Router.insert_delivery(actor, %{
          kind: "wait",
          dedupe: "wait:#{wait.id}",
          event_id: event.id,
          event_seq: event.seq,
          wait: wait.name
        })

      nil ->
        Repo.insert!(%{wait | inserted_at: now, updated_at: now})

        if wait.deadline_at do
          put_timer(actor, "deadline", wait.name, wait.deadline_at, now)
        end
    end
  end

  defp apply_timers(actor, _lease, result, now) do
    if result.cancel_timers != [] do
      Repo.delete_all(
        from t in Timer,
          where: t.actor_id == ^actor.id and t.kind == "timer" and t.name in ^result.cancel_timers
      )
    end

    existing =
      Repo.aggregate(
        from(t in Timer, where: t.actor_id == ^actor.id and t.kind == "timer"),
        :count
      )

    if existing + length(result.timers) > @max_timers do
      {:error, "an actor may hold at most #{@max_timers} timers"}
    else
      Enum.each(result.timers, &put_timer(actor, "timer", &1["name"], &1["at"], now))
      :ok
    end
  end

  @doc "Sets an actor's timer (or a wait's deadline), replacing one of the same kind and name."
  def put_timer(actor, kind, name, %DateTime{} = at, now) do
    at = usec(at)

    Repo.insert_all(
      Timer,
      [
        %{
          id: UUIDv7.generate(),
          org_id: actor.org_id,
          extension_id: actor.extension_id,
          actor_id: actor.id,
          name: name,
          kind: kind,
          fire_at: at,
          inserted_at: now,
          updated_at: now
        }
      ],
      on_conflict: [set: [fire_at: at, updated_at: now]],
      conflict_target: [:actor_id, :kind, :name]
    )

    Bree.Extensions.Timers.schedule(actor.org_id, at)
  end

  # Validates a handler's answer (protocol, *Deliveries*).
  defp validate(answer, lease) do
    state = Map.get(answer, "state")
    keep = not Map.has_key?(answer, "state") or is_nil(state)

    with :ok <- check(keep or is_map(state), "state must be an object"),
         :ok <-
           check(
             keep or byte_size(Jason.encode!(state)) <= @max_state_bytes,
             "state is larger than #{@max_state_bytes} bytes"
           ),
         {:ok, waits} <- waits(answer["waits"] || []),
         {:ok, timers} <- timers(answer["timers"] || []),
         {:ok, cancel_waits} <- names(answer["cancel_waits"] || [], "cancel_waits"),
         {:ok, cancel_timers} <- names(answer["cancel_timers"] || [], "cancel_timers") do
      {:ok,
       %{
         keep_state: keep,
         state: state,
         state_version: answer["state_version"] || lease.version.manifest["state_version"],
         waits: waits,
         timers: timers,
         cancel_waits: cancel_waits,
         cancel_timers: cancel_timers,
         done: answer["done"] == true,
         decline: answer["decline"] == true
       }}
    end
  end

  @ident ~r/^[A-Za-z0-9_:.-]{1,100}$/

  defp waits(list) when is_list(list) and length(list) <= @max_waits do
    Enum.reduce_while(list, {:ok, []}, fn w, {:ok, acc} ->
      case wait(w) do
        {:ok, w} -> {:cont, {:ok, [w | acc]}}
        e -> {:halt, e}
      end
    end)
    |> then(fn
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      e -> e
    end)
  end

  defp waits(_), do: {:error, "waits is a list of at most #{@max_waits}"}

  defp wait(%{"name" => name, "source" => source, "type" => type, "match" => %{} = match} = w)
       when is_binary(name) and is_binary(source) and is_binary(type) and map_size(match) > 0 do
    alias Bree.Extensions.Conditions

    with :ok <- check(Regex.match?(@ident, name), "wait name #{inspect(name)} is invalid"),
         :ok <-
           check(
             Enum.all?(match, fn {p, v} ->
               Conditions.validate_path(p) == :ok and
                 (is_binary(v) or is_number(v) or is_boolean(v))
             end),
             "wait #{name}: match is paths to scalar values"
           ),
         :ok <- prefix(Conditions.validate(w["where"] || %{}), "wait #{name}"),
         {:ok, deadline} <- optional_time(w["deadline"], "wait #{name}: deadline") do
      {:ok, Map.put(w, "deadline", deadline)}
    end
  end

  defp wait(_),
    do: {:error, "a wait needs name, source, type and a match with at least one value"}

  defp timers(list) when is_list(list) and length(list) <= @max_timers do
    Enum.reduce_while(list, {:ok, []}, fn
      %{"name" => name, "at" => at} = t, {:ok, acc} when is_binary(name) ->
        with :ok <- check(Regex.match?(@ident, name), "timer name #{inspect(name)} is invalid"),
             {:ok, at} <- optional_time(at, "timer #{name}: at"),
             :ok <- check(at != nil, "timer #{name} needs at") do
          {:cont, {:ok, [Map.put(t, "at", at) | acc]}}
        else
          e -> {:halt, e}
        end

      _, _ ->
        {:halt, {:error, "a timer needs name and at"}}
    end)
    |> then(fn
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      e -> e
    end)
  end

  defp timers(_), do: {:error, "timers is a list of at most #{@max_timers}"}

  defp names(list, what) when is_list(list) do
    if Enum.all?(list, &is_binary/1),
      do: {:ok, list},
      else: {:error, "#{what} is a list of names"}
  end

  defp names(_, what), do: {:error, "#{what} is a list of names"}

  defp optional_time(nil, _), do: {:ok, nil}

  defp optional_time(s, what) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} ->
        {:ok, usec(DateTime.shift_zone!(dt, "Etc/UTC"))}

      _ ->
        {:error, "#{what} isn't an RFC 3339 time"}
    end
  end

  defp optional_time(_, what), do: {:error, "#{what} isn't an RFC 3339 time"}

  @doc "A time with the microsecond precision the timers' columns take."
  def usec(%DateTime{microsecond: {us, _}} = dt), do: %{dt | microsecond: {us, 6}}

  defp prefix(:ok, _), do: :ok
  defp prefix({:error, m}, what), do: {:error, "#{what}: #{m}"}

  defp check(true, _), do: :ok
  defp check(_, message), do: {:error, message}

  # A failed attempt: tried again later, or the actor parks.
  defp fail(lease, message, meta, elapsed) do
    message = String.slice(message, 0, 2000)

    Repo.transact(fn ->
      case Repo.one(
             from a in Actor,
               where: a.id == ^lease.actor.id and a.lease_attempt == ^lease.attempt,
               lock: "FOR NO KEY UPDATE"
           ) do
        nil ->
          {:ok, :stale}

        actor ->
          delivery = Repo.get!(Delivery, lease.delivery.id)
          now = Bree.Clock.now()

          if delivery.attempts >= max_attempts() do
            Repo.update!(Ecto.Changeset.change(delivery, last_error: message))

            Repo.update!(
              Ecto.Changeset.change(actor,
                status: "parked",
                parked_reason:
                  "delivery #{delivery.id} failed #{delivery.attempts} times: #{message}",
                parked_at: now,
                lease_expires_at: nil,
                lease_token_hash: nil,
                lease_delivery_id: nil
              )
            )

            Audit.record!(actor.org_id, "extension.actor_parked",
              principal_id: lease.extension.principal_id,
              subject: actor,
              outcome: "error",
              data: %{delivery: delivery.id, error: message}
            )

            {:ok, :parked}
          else
            next = DateTime.add(now, backoff_ms(delivery.attempts), :millisecond)
            Repo.update!(Ecto.Changeset.change(delivery, last_error: message, available_at: next))
            release(actor)
            {:ok, {:retry, next}}
          end
      end
    end)
    |> case do
      {:ok, :parked} ->
        Logger.error("extension actor parked: #{message}", meta)
        Feed.finished(lease, "parked", elapsed, %{error: message})
        breaker(lease)

      {:ok, {:retry, next}} ->
        Logger.warning("extension delivery failed, to be tried again: #{message}", meta)
        Feed.finished(lease, "retry", elapsed, %{error: message, next_at: next})

      {:ok, :stale} ->
        Logger.warning("extension delivery failed after its lease moved on: #{message}", meta)
    end
  end

  @doc "How long before attempt `n + 1`."
  def backoff_ms(n),
    do: config(:backoff_ms, fn n -> min(10_000 * Integer.pow(2, max(n - 1, 0)), 900_000) end).(n)

  # Several actors of one version parked in a short time: the version is broken.
  defp breaker(lease) do
    {count, seconds} = config(:park_breaker, @park_breaker)
    since = DateTime.add(Bree.Clock.now(), -seconds, :second)

    parked =
      Repo.aggregate(
        from(a in Actor,
          where:
            a.extension_id == ^lease.extension.id and a.status == "parked" and
              a.parked_at >= ^since
        ),
        :count
      )

    if parked >= count do
      reason = "#{parked} actors parked within #{seconds} seconds; the version may be broken"

      Repo.update_all(
        from(e in Extension, where: e.id == ^lease.extension.id and e.status == "active"),
        set: [status: "paused", paused_reason: reason, updated_at: DateTime.utc_now()]
      )

      Audit.record!(lease.extension.org_id, "extension.paused",
        principal_id: lease.extension.principal_id,
        subject: lease.extension,
        outcome: "error",
        data: %{reason: reason}
      )

      Logger.error("extension paused: #{reason}", meta(lease))
    end
  end

  @doc """
  Wakes every actor with a due delivery and no live lease: a wake-up lost to
  a crash, or a node that died mid-delivery, is found within a minute.
  """
  def sweep do
    now = Bree.Clock.now()

    Repo.system(fn ->
      Repo.all(
        from a in Actor,
          join: d in Delivery,
          on: d.actor_id == a.id and d.status == "pending" and d.available_at <= ^now,
          where:
            a.status == "active" and (is_nil(a.lease_expires_at) or a.lease_expires_at < ^now),
          distinct: true,
          select: {a.org_id, a.id},
          limit: 1000
      )
    end)
    |> Enum.each(fn {org_id, id} -> wake_id(org_id, id) end)
  end

  @doc "Log metadata for a lease."
  def meta(lease) do
    [
      org_id: lease.actor.org_id,
      extension: lease.extension.name,
      version: lease.version.digest,
      actor: lease.actor.id,
      key: lease.actor.key,
      delivery: lease.delivery.id,
      event: lease.delivery.event_id,
      attempt: lease.delivery.attempts
    ]
  end

  @doc "The base URL workers call actions at."
  def api_url(%Bree.Extensions.Version{origin: "build"}), do: Bree.Extensions.Hosting.api_url()
  def api_url(_version), do: api_url()

  def api_url do
    Application.get_env(:bree, Bree.Extensions, [])[:api_url] ||
      String.trim_trailing(Application.get_env(:bree, :public_url) || "", "/") <> "/ext/v1"
  end

  @doc "The hash a token is stored as."
  def hash(token), do: :crypto.hash(:sha256, token)

  defp config(key, default), do: Application.get_env(:bree, __MODULE__, [])[key] || default
end
