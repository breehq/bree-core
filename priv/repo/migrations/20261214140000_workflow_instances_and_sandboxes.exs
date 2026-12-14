defmodule Bree.Repo.Migrations.WorkflowInstancesAndSandboxes do
  use Ecto.Migration

  # An extension's per-entity record is a workflow instance, and what Substrate
  # calls an actor is a sandbox. Renamed in place: data, policies and grants stay.

  @tables [
    {"extension_actors", "extension_workflow_instances"},
    {"extension_actor_keys", "extension_workflow_instance_keys"}
  ]

  @columns [
    {"extension_workflow_instance_keys", "actor_type", "workflow_instance_type"},
    {"extension_workflow_instance_keys", "actor_id", "workflow_instance_id"},
    {"extension_subscriptions", "actor_type", "workflow_instance_type"},
    {"extension_deliveries", "actor_id", "workflow_instance_id"},
    {"extension_waits", "actor_id", "workflow_instance_id"},
    {"extension_timers", "actor_id", "workflow_instance_id"},
    {"extension_origins", "actor_id", "workflow_instance_id"},
    {"extension_intents", "actor_id", "workflow_instance_id"},
    {"extension_agent_runs", "actor_id", "workflow_instance_id"},
    {"agents", "actor_name", "sandbox_name"},
    {"agents", "previous_actor", "previous_sandbox"},
    {"agents", "next_actor", "next_sandbox"},
    {"environment_builds", "warm_actor", "warm_sandbox"},
    {"extension_workers", "actor_name", "sandbox_name"}
  ]

  @indexes [
    {"extension_actors_org_id_id_index", "extension_workflow_instances_org_id_id_index"},
    {"extension_actors_extension_id_status_index",
     "extension_workflow_instances_extension_id_status_index"},
    {"extension_actors_lease_token_hash_index",
     "extension_workflow_instances_lease_token_hash_index"},
    {"extension_actor_keys_actor_id_index",
     "extension_workflow_instance_keys_workflow_instance_id_index"},
    {"extension_subscriptions_version_id_actor_type_subscription_index",
     "extension_subscriptions_version_id_workflow_instance_type_subsc"},
    {"extension_deliveries_actor_id_dedupe_index",
     "extension_deliveries_workflow_instance_id_dedupe_index"},
    {"extension_deliveries_actor_id_position_index",
     "extension_deliveries_workflow_instance_id_position_index"},
    {"extension_waits_actor_id_name_index", "extension_waits_workflow_instance_id_name_index"},
    {"extension_timers_actor_id_kind_name_index",
     "extension_timers_workflow_instance_id_kind_name_index"},
    {"extension_intents_actor_id_index", "extension_intents_workflow_instance_id_index"},
    {"extension_agent_runs_actor_id_name_index",
     "extension_agent_runs_workflow_instance_id_name_index"},
    {"agents_org_id_actor_name_index", "agents_org_id_sandbox_name_index"},
    {"extension_workers_actor_name_index", "extension_workers_sandbox_name_index"}
  ]

  @constraints [
    {"extension_workflow_instances", "extension_actors_pkey",
     "extension_workflow_instances_pkey"},
    {"extension_workflow_instances", "extension_actors_org_id_fkey",
     "extension_workflow_instances_org_id_fkey"},
    {"extension_workflow_instances", "extension_actors_extension_id_fkey",
     "extension_workflow_instances_extension_id_fkey"},
    {"extension_workflow_instance_keys", "extension_actor_keys_pkey",
     "extension_workflow_instance_keys_pkey"},
    {"extension_workflow_instance_keys", "extension_actor_keys_org_id_fkey",
     "extension_workflow_instance_keys_org_id_fkey"},
    {"extension_workflow_instance_keys", "extension_actor_keys_extension_id_fkey",
     "extension_workflow_instance_keys_extension_id_fkey"},
    {"extension_workflow_instance_keys", "extension_actor_keys_actor_id_fkey",
     "extension_workflow_instance_keys_workflow_instance_id_fkey"},
    {"extension_deliveries", "extension_deliveries_actor_id_fkey",
     "extension_deliveries_workflow_instance_id_fkey"},
    {"extension_waits", "extension_waits_actor_id_fkey",
     "extension_waits_workflow_instance_id_fkey"},
    {"extension_timers", "extension_timers_actor_id_fkey",
     "extension_timers_workflow_instance_id_fkey"}
  ]

  @audit_actions [
    {"extension.actor_parked", "extension.workflow_instance_parked"},
    {"extension.actor_unparked", "extension.workflow_instance_unparked"}
  ]

  def up do
    for {from, to} <- @tables, do: rename(table(from), to: table(to))

    for {t, from, to} <- @columns,
        do: rename(table(t), String.to_atom(from), to: String.to_atom(to))

    for {from, to} <- @indexes, do: execute("ALTER INDEX #{from} RENAME TO #{to}")

    for {t, from, to} <- @constraints,
        do: execute("ALTER TABLE #{t} RENAME CONSTRAINT #{from} TO #{to}")

    flush()
    system()

    manifests(%{
      "actors" => "workflow_instances",
      "actor_type" => "workflow_instance_type",
      "protocol" => 2
    })

    key("events", "causation", "actor_id", "workflow_instance_id")
    execute("UPDATE events SET type = 'workflow_instance.emitted' WHERE type = 'actor.emitted'")

    delivered_events(
      "actor.emitted",
      "workflow_instance.emitted",
      "actor_id",
      "workflow_instance_id"
    )

    journal("actors.emit", "workflow_instances.emit", "actor_id", "workflow_instance_id")

    audit(@audit_actions, "Actor", "WorkflowInstance", [
      {"actor", "sandbox"},
      {"actors", "sandboxes"}
    ])

    jobs("actor_id", "workflow_instance_id", "actor", "sandbox")
  end

  def down do
    system()

    manifests(%{
      "workflow_instances" => "actors",
      "workflow_instance_type" => "actor_type",
      "protocol" => 1
    })

    key("events", "causation", "workflow_instance_id", "actor_id")
    execute("UPDATE events SET type = 'actor.emitted' WHERE type = 'workflow_instance.emitted'")

    delivered_events(
      "workflow_instance.emitted",
      "actor.emitted",
      "workflow_instance_id",
      "actor_id"
    )

    journal("workflow_instances.emit", "actors.emit", "workflow_instance_id", "actor_id")

    audit(
      Enum.map(@audit_actions, fn {a, b} -> {b, a} end),
      "WorkflowInstance",
      "Actor",
      [{"sandbox", "actor"}, {"sandboxes", "actors"}]
    )

    jobs("workflow_instance_id", "actor_id", "sandbox", "actor")

    for {t, from, to} <- Enum.reverse(@constraints),
        do: execute("ALTER TABLE #{t} RENAME CONSTRAINT #{to} TO #{from}")

    for {from, to} <- Enum.reverse(@indexes), do: execute("ALTER INDEX #{to} RENAME TO #{from}")

    for {t, from, to} <- Enum.reverse(@columns),
        do: rename(table(t), String.to_atom(to), to: String.to_atom(from))

    for {from, to} <- Enum.reverse(@tables), do: rename(table(to), to: table(from))
  end

  # Row-level security hides every organization's rows unless the transaction is in system scope.
  defp system, do: repo().query!("SELECT set_config('bree.system', 'on', true)")

  # A stored manifest's list of types, the type its schedules and tools name, and its protocol.
  defp manifests(%{"protocol" => protocol} = names) do
    [{list_from, list_to}] = for {f, t} <- names, f in ~w(actors workflow_instances), do: {f, t}

    [{type_from, type_to}] =
      for {f, t} <- names, f in ~w(actor_type workflow_instance_type), do: {f, t}

    each = fn field ->
      """
      coalesce((SELECT jsonb_agg(CASE WHEN e ? '#{type_from}'
                  THEN (e - '#{type_from}') || jsonb_build_object('#{type_to}', e -> '#{type_from}')
                  ELSE e END ORDER BY i)
                FROM jsonb_array_elements(manifest -> '#{field}') WITH ORDINALITY AS x(e, i)), '[]'::jsonb)
      """
    end

    execute("""
    UPDATE extension_versions SET manifest =
      (manifest - '#{list_from}' - 'schedules' - 'tools') || jsonb_build_object(
        'protocol', #{protocol},
        '#{list_to}', coalesce(manifest -> '#{list_from}', '[]'::jsonb),
        'schedules', #{each.("schedules")},
        'tools', #{each.("tools")})
    WHERE manifest ? '#{list_from}'
    """)
  end

  defp key(table, column, from, to) do
    execute("""
    UPDATE #{table}
    SET #{column} = (#{column} - '#{from}') || jsonb_build_object('#{to}', #{column} -> '#{from}')
    WHERE #{column} ? '#{from}'
    """)
  end

  # Synthetic events a delivery carries (emitted, task and timer events).
  defp delivered_events(type_from, type_to, key_from, key_to) do
    execute("""
    UPDATE extension_deliveries
    SET payload = jsonb_set(payload, '{event,type}', to_jsonb('#{type_to}'::text))
    WHERE payload -> 'event' ->> 'type' = '#{type_from}'
    """)

    execute("""
    UPDATE extension_deliveries
    SET payload = jsonb_set(payload, '{event,causation}',
      ((payload -> 'event' -> 'causation') - '#{key_from}')
        || jsonb_build_object('#{key_to}', payload -> 'event' -> 'causation' -> '#{key_from}'))
    WHERE payload -> 'event' -> 'causation' ? '#{key_from}'
    """)
  end

  # A retry compares its call with the journaled one by a hash over the action's name.
  defp journal(from, to, key_from, key_to) do
    flush()

    for [delivery, seq, request] <-
          repo().query!(
            "SELECT delivery_id, seq, request FROM extension_journal WHERE action = $1",
            [from]
          ).rows do
      hash =
        if request["truncated"],
          do: nil,
          else:
            :crypto.hash(:sha256, to <> "\n" <> canonical(request)) |> Base.encode16(case: :lower)

      repo().query!(
        """
        UPDATE extension_journal SET action = $1, request_hash = coalesce($2, request_hash),
          response = CASE WHEN response ? $3
            THEN (response - $3) || jsonb_build_object($4::text, response -> $3) ELSE response END
        WHERE delivery_id = $5 AND seq = $6
        """,
        [to, hash, key_from, key_to, delivery, seq]
      )
    end
  end

  defp canonical(term), do: term |> sort_keys() |> Jason.encode!()

  defp sort_keys(%{} = m),
    do: m |> Enum.sort_by(&elem(&1, 0)) |> Enum.map(fn {k, v} -> [k, sort_keys(v)] end)

  defp sort_keys(l) when is_list(l), do: Enum.map(l, &sort_keys/1)
  defp sort_keys(v), do: v

  defp audit(actions, subject_from, subject_to, data_keys) do
    for {from, to} <- actions,
        do: execute("UPDATE audit_events SET action = '#{to}' WHERE action = '#{from}'")

    execute(
      "UPDATE audit_events SET subject_type = '#{subject_to}' WHERE subject_type = '#{subject_from}'"
    )

    for {from, to} <- data_keys, do: key("audit_events", "data", from, to)
  end

  defp jobs(deliver_from, deliver_to, start_from, start_to) do
    execute("""
    UPDATE oban_jobs
    SET args = (args - '#{deliver_from}') || jsonb_build_object('#{deliver_to}', args -> '#{deliver_from}')
    WHERE worker = 'Bree.Jobs.ExtensionDeliver' AND args ? '#{deliver_from}'
    """)

    execute("""
    UPDATE oban_jobs
    SET args = (args - '#{start_from}') || jsonb_build_object('#{start_to}', args -> '#{start_from}')
    WHERE worker = 'Bree.Jobs.ExtensionWorkerStart' AND args ? '#{start_from}'
    """)
  end
end
