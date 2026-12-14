defmodule Bree.Repo.Migrations.Extensions do
  use Ecto.Migration

  import Bree.Repo.Isolation

  # ADR 0030: the event stream, extensions and their versions, compiled
  # subscriptions, workflow instances with their keys, waits and timers, deliveries,
  # the effect journal, and what the core records to know what an extension caused.

  def up do
    create table(:event_streams, primary_key: false) do
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :seq, :bigint, null: false, default: 0
      add :routed_seq, :bigint, null: false, default: 0
    end

    org_isolated("event_streams")

    create table(:events, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :seq, :bigint, null: false
      add :source, :string, null: false
      add :type, :string, null: false
      add :action, :string
      add :connector, :string
      add :source_delivery_id, :string
      add :resources, :map, null: false, default: %{}
      add :repository_id, :uuid
      add :channel, :string
      add :causation, :map, null: false, default: %{}
      add :headers, :map, null: false, default: %{}
      add :payload, :map, null: false
      add :received_at, :utc_datetime_usec, null: false
    end

    create unique_index(:events, [:org_id, :seq])
    create index(:events, [:org_id, :source, :type, :seq])
    create index(:events, [:received_at])

    create unique_index(:events, [:org_id, :source, :connector, :source_delivery_id],
             where: "source_delivery_id IS NOT NULL",
             nulls_distinct: false
           )

    org_isolated("events")

    create table(:extensions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :name, :string, null: false

      add :principal_id, references(:principals, type: :uuid, with: [org_id: :org_id]),
        null: false

      add :status, :string, null: false, default: "active"
      add :paused_reason, :text
      add :active_version_id, :uuid
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:extensions, [:org_id, :name])
    create unique_index(:extensions, [:org_id, :id])
    org_isolated("extensions")

    create table(:extension_versions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :extension_id,
          references(:extensions, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          null: false

      add :digest, :string, null: false
      add :origin, :string, null: false
      add :worker_url, :string
      add :worker_secret, :binary
      add :manifest, :map, null: false
      add :permissions, :map, null: false
      add :status, :string, null: false
      add :registered_by_id, references(:principals, type: :uuid, with: [org_id: :org_id])
      add :approved_by_id, references(:principals, type: :uuid, with: [org_id: :org_id])
      add :approved_at, :utc_datetime_usec
      add :merged_by_id, references(:principals, type: :uuid, with: [org_id: :org_id])
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:extension_versions, [:org_id, :id])
    create unique_index(:extension_versions, [:extension_id, :digest])
    org_isolated("extension_versions")

    create table(:extension_subscriptions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :extension_id,
          references(:extensions, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          null: false

      add :version_id,
          references(:extension_versions,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :subscription, :string, null: false
      add :actor_type, :string, null: false
      add :source, :string, null: false
      add :type, :string, null: false
      add :actions, {:array, :string}
      add :connector, :string
      add :where, :map, null: false, default: %{}
      add :key, :text, null: false
      add :start, :boolean, null: false, default: false
      add :non_members, :boolean, null: false, default: false
    end

    create index(:extension_subscriptions, [:org_id, :source, :type])
    create unique_index(:extension_subscriptions, [:version_id, :actor_type, :subscription])
    org_isolated("extension_subscriptions")

    create table(:extension_actors, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :extension_id,
          references(:extensions, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          null: false

      add :type, :string, null: false
      add :key, :text, null: false
      add :status, :string, null: false, default: "active"
      add :created, :boolean, null: false, default: false
      add :state, :map
      add :state_version, :integer
      add :written_by_id, :uuid
      add :lease_attempt, :bigint, null: false, default: 0
      add :lease_token_hash, :binary
      add :lease_delivery_id, :uuid
      add :lease_expires_at, :utc_datetime_usec
      add :parked_reason, :text
      add :parked_at, :utc_datetime_usec
      add :done_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:extension_actors, [:org_id, :id])
    create index(:extension_actors, [:extension_id, :status])
    org_isolated("extension_actors")

    create table(:extension_actor_keys, primary_key: false) do
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :extension_id,
          references(:extensions, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          primary_key: true

      add :actor_type, :string, primary_key: true
      add :key, :text, primary_key: true

      add :actor_id,
          references(:extension_actors,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :claimed_seq, :bigint
    end

    create index(:extension_actor_keys, [:actor_id])
    org_isolated("extension_actor_keys")

    create table(:extension_deliveries, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :position, :bigserial, null: false
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :extension_id,
          references(:extensions, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          null: false

      add :actor_id,
          references(:extension_actors,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :kind, :string, null: false
      add :dedupe, :string, null: false
      add :event_id, :uuid
      add :event_seq, :bigint
      add :subscription, :string
      add :wait, :string
      add :timer, :string
      add :payload, :map
      add :status, :string, null: false, default: "pending"
      add :attempts, :integer, null: false, default: 0
      add :available_at, :utc_datetime_usec, null: false
      add :last_error, :text
      add :version_id, :uuid
      add :summary, :map
      add :started_at, :utc_datetime_usec
      add :finished_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:extension_deliveries, [:actor_id, :dedupe])
    create index(:extension_deliveries, [:actor_id, :position], where: "status = 'pending'")
    create index(:extension_deliveries, [:extension_id, :status])
    create index(:extension_deliveries, [:finished_at])
    org_isolated("extension_deliveries")

    create table(:extension_waits, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :extension_id,
          references(:extensions, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          null: false

      add :actor_id,
          references(:extension_actors,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :name, :string, null: false
      add :source, :string, null: false
      add :type, :string, null: false
      add :actions, {:array, :string}
      add :connector, :string
      add :match_path, :text, null: false
      add :match_value, :text, null: false
      add :match, :map, null: false
      add :where, :map, null: false, default: %{}
      add :from_seq, :bigint, null: false
      add :deadline_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:extension_waits, [:actor_id, :name])
    create index(:extension_waits, [:org_id, :source, :type, :match_value])
    org_isolated("extension_waits")

    create table(:extension_timers, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :extension_id,
          references(:extensions, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          null: false

      add :actor_id,
          references(:extension_actors,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :name, :string, null: false
      add :kind, :string, null: false
      add :fire_at, :utc_datetime_usec, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:extension_timers, [:actor_id, :kind, :name])
    create index(:extension_timers, [:fire_at])
    org_isolated("extension_timers")

    create table(:extension_journal, primary_key: false) do
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :delivery_id, :uuid, primary_key: true
      add :seq, :integer, primary_key: true
      add :extension_id, :uuid, null: false
      add :action, :string, null: false
      add :request_hash, :string, null: false
      add :request, :map, null: false
      add :status, :string, null: false
      add :response, :map
      add :attempt, :bigint, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create index(:extension_journal, [:inserted_at])
    org_isolated("extension_journal")

    create table(:extension_origins, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :extension_id,
          references(:extensions, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          null: false

      add :actor_id, :uuid, null: false
      add :kind, :string, null: false
      add :ref, :string, null: false
      add :tools, {:array, :string}, null: false, default: []
      add :event_id, :uuid
      add :hops, :integer, null: false, default: 0
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:extension_origins, [:org_id, :kind, :ref])
    org_isolated("extension_origins")

    create table(:extension_intents, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :extension_id,
          references(:extensions, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          null: false

      add :actor_id, :uuid, null: false
      add :button, :string, null: false
      add :action, :string
      add :arguments, :map, null: false
      add :label, :string, null: false
      add :used_by_id, references(:principals, type: :uuid, with: [org_id: :org_id])
      add :used_at, :utc_datetime_usec
      add :delivery_id, :uuid
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:extension_intents, [:actor_id])
    org_isolated("extension_intents")

    create table(:extension_agent_runs, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :extension_id,
          references(:extensions, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          null: false

      add :actor_id, :uuid, null: false
      add :name, :string, null: false
      add :agent_id, :uuid
      add :status, :string, null: false
      add :request, :map, null: false
      add :answer, :map
      add :error, :text
      timestamps(type: :utc_datetime_usec)
    end

    create index(:extension_agent_runs, [:actor_id, :name])
    org_isolated("extension_agent_runs")
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
