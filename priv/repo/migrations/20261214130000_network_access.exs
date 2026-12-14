defmodule Bree.Repo.Migrations.NetworkAccess do
  use Ecto.Migration

  import Bree.Repo.Isolation

  def up do
    create unique_index(:tasks, [:org_id, :id])

    create table(:network_settings, primary_key: false) do
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :ceiling, {:array, :string}, null: false, default: []
      add :member_ceiling, {:array, :string}, null: false, default: []
      add :requests_enabled, :boolean, null: false, default: false
      add :request_kinds, {:array, :string}, null: false, default: ["task"]
      add :request_repositories, {:array, :string}, null: false, default: []
      timestamps(type: :utc_datetime_usec)
    end

    create table(:network_rules, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :preset, :string
      add :hosts, {:array, :string}, null: false, default: []
      add :ports, {:array, :integer}, null: false, default: []
      add :mode, :string
      add :kinds, {:array, :string}, null: false
      add :repositories, {:array, :string}, null: false, default: []
      add :created_by_id, references(:principals, type: :uuid, with: [org_id: :org_id])
      timestamps(type: :utc_datetime_usec)
    end

    create index(:network_rules, [:org_id])

    create constraint(:network_rules, :preset_or_hosts,
             check:
               "(preset IS NOT NULL AND cardinality(hosts) = 0 AND mode IS NULL) OR (preset IS NULL AND cardinality(hosts) > 0 AND mode IS NOT NULL)"
           )

    create table(:network_requests, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :agent_id,
          references(:agents, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          null: false

      add :task_id,
          references(:tasks, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all)

      add :principal_id, references(:principals, type: :uuid, with: [org_id: :org_id]),
        null: false

      add :hosts, {:array, :string}, null: false
      add :ports, {:array, :integer}, null: false
      add :mode, :string, null: false
      add :reason, :text, null: false
      add :context, :map, null: false, default: %{}
      add :status, :string, null: false
      add :scope, :string
      add :rule_id, references(:network_rules, type: :uuid, on_delete: :nilify_all)
      add :decided_by_id, references(:principals, type: :uuid, with: [org_id: :org_id])
      add :decided_at, :utc_datetime_usec
      add :expires_at, :utc_datetime_usec, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create index(:network_requests, [:org_id, :status])
    create index(:network_requests, [:agent_id, :inserted_at])
    create index(:network_requests, [:status, :expires_at], where: "status = 'pending'")

    alter table(:environment_builds) do
      add :network, :map
    end

    org_isolated(:network_settings)
    org_isolated(:network_rules)
    org_isolated(:network_requests)

    flush()

    # Every organization starts with the package registries for task and run agents.
    repo().query!("SELECT set_config('bree.system', 'on', true)")

    for [org_id] <- repo().query!("SELECT id FROM organizations").rows do
      repo().query!(
        """
        INSERT INTO network_rules (id, org_id, preset, kinds, inserted_at, updated_at)
        VALUES ($1, $2, 'package-registries', '{task,run}', now(), now())
        """,
        [Ecto.UUID.dump!(UUIDv7.generate()), org_id]
      )
    end
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
