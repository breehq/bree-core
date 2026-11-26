defmodule Bree.Repo.Migrations.CreateEnvironmentBuilds do
  use Ecto.Migration

  # ADR 0016: builds of an environment from a source tree, and the build each
  # environment's workspaces start from.

  def change do
    create table(:environment_builds, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :environment_id,
          references(:environments, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          null: false

      add :principal_id, references(:principals, type: :uuid, with: [org_id: :org_id]),
        null: false

      add :tree, :string, null: false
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
    create index(:environment_builds, [:org_id, :environment_id, :inserted_at])
    create index(:environment_builds, [:org_id, :key], where: "status = 'ready'")

    alter table(:environments) do
      add :build_id,
          references(:environment_builds,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :nothing
          )
    end

    execute "ALTER TABLE environment_builds ENABLE ROW LEVEL SECURITY",
            "ALTER TABLE environment_builds DISABLE ROW LEVEL SECURITY"

    execute "ALTER TABLE environment_builds FORCE ROW LEVEL SECURITY",
            "ALTER TABLE environment_builds NO FORCE ROW LEVEL SECURITY"

    execute """
            CREATE POLICY org_isolation ON environment_builds
              USING (bree_system() OR org_id = bree_org())
              WITH CHECK (bree_system() OR org_id = bree_org())
            """,
            "DROP POLICY org_isolation ON environment_builds"
  end
end
