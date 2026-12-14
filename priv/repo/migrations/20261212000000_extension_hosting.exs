defmodule Bree.Repo.Migrations.ExtensionHosting do
  use Ecto.Migration

  import Bree.Repo.Isolation

  # ADR 0030: an organization's extensions repository, built by Bree and
  # deployed on merges to its default branch; each version Bree built runs in
  # a worker of its own, in its own sandbox.

  def up do
    create table(:extension_hosts, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :repository_id,
          references(:git_repositories,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :environment, :string, null: false
      add :head_commit, :string
      add :head_contents, :string
      add :head_pushed_by_id, references(:principals, type: :uuid, with: [org_id: :org_id])
      add :deployed_build_id, :uuid
      add :status, :string, null: false
      add :error, :text
      add :configured_by_id, references(:principals, type: :uuid, with: [org_id: :org_id])
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:extension_hosts, [:org_id])
    create unique_index(:extension_hosts, [:org_id, :id])
    org_isolated("extension_hosts")

    alter table(:extension_versions) do
      add :build_id,
          references(:environment_builds,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :nilify_all
          )
    end

    create table(:extension_workers, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :version_id,
          references(:extension_versions,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :actor_name, :string, null: false
      add :status, :string, null: false
      add :error, :text
      add :last_active_at, :utc_datetime_usec
      add :suspended_at, :utc_datetime_usec
      add :retired_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:extension_workers, [:org_id, :id])
    create unique_index(:extension_workers, [:version_id])
    create unique_index(:extension_workers, [:actor_name])
    create index(:extension_workers, [:status])
    org_isolated("extension_workers")
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
