defmodule Bree.Repo.Migrations.CreateEnvironments do
  use Ecto.Migration

  # ADR 0014: an organization's environments, each with its own template, and
  # the environment each task works in.

  def change do
    create table(:environments, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :name, :string, null: false
      add :status, :string, null: false
      add :template, :string
      add :spec_digest, :string
      add :error, :text
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:environments, [:org_id, :name])
    create unique_index(:environments, [:org_id, :id])

    alter table(:tasks) do
      add :environment_id, references(:environments, type: :uuid, with: [org_id: :org_id]),
        null: false
    end

    execute "ALTER TABLE environments ENABLE ROW LEVEL SECURITY",
            "ALTER TABLE environments DISABLE ROW LEVEL SECURITY"

    execute "ALTER TABLE environments FORCE ROW LEVEL SECURITY",
            "ALTER TABLE environments NO FORCE ROW LEVEL SECURITY"

    execute """
            CREATE POLICY org_isolation ON environments
              USING (bree_system() OR org_id = bree_org())
              WITH CHECK (bree_system() OR org_id = bree_org())
            """,
            "DROP POLICY org_isolation ON environments"
  end
end
