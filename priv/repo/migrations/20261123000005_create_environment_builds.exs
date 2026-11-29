defmodule Bree.Repo.Migrations.CreateEnvironmentBuilds do
  use Ecto.Migration

  import Bree.Repo.Isolation

  # ADRs 0019, 0022 and 0023: builds of a repository's environment at a
  # commit or a task's workspace, found by digest, and organizations' build
  # settings.

  def up do
    create table(:environment_builds, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :principal_id, references(:principals, type: :uuid, with: [org_id: :org_id]),
        null: false

      add :repository_id,
          references(:git_repositories, type: :uuid, with: [org_id: :org_id]),
          null: false

      add :environment, :string, null: false
      add :ref, :string
      add :commit, :string, null: false
      add :task_id, references(:tasks, type: :uuid)
      add :tree, :string, null: false
      add :digest, :string, null: false
      add :options, :map, null: false, default: %{}
      add :status, :string, null: false
      add :steps, :map, null: false, default: %{}
      add :image, :string
      add :runtime, :map
      add :key, :string
      add :template, :string
      add :warm_tag, :string
      add :error, :text
      add :finished_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:environment_builds, [:org_id, :id])
    create index(:environment_builds, [:org_id, :key], where: "status = 'ready'")
    create index(:environment_builds, [:org_id, :repository_id, :environment, :digest])
    create index(:environment_builds, [:org_id, :task_id], where: "task_id IS NOT NULL")

    alter table(:tasks) do
      add :build_id, references(:environment_builds, type: :uuid, with: [org_id: :org_id])
    end

    create table(:build_settings, primary_key: false) do
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :executor_idle_minutes, :integer
      timestamps(type: :utc_datetime_usec)
    end

    org_isolated(:environment_builds)
    org_isolated(:build_settings)
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
