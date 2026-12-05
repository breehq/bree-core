defmodule Bree.Repo.Migrations.CoordinatorClaims do
  use Ecto.Migration

  import Bree.Repo.Isolation

  # ADR 0028: each core node's incarnation, and which one owns each
  # coordinator, at an epoch that rises with every change of owner.

  def up do
    create table(:core_instances, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :node, :string, null: false
      add :version, :string, null: false
      add :started_at, :utc_datetime_usec, null: false
      add :heartbeat_at, :utc_datetime_usec, null: false
    end

    execute "CREATE SEQUENCE coordinator_epochs"

    create table(:coordinator_claims, primary_key: false) do
      add :kind, :string, primary_key: true
      add :key, :string, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :instance_id, :uuid
      add :epoch, :bigint, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create index(:coordinator_claims, [:instance_id])
    org_isolated("coordinator_claims")
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
