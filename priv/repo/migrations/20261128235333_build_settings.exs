defmodule Bree.Repo.Migrations.BuildSettings do
  use Ecto.Migration

  def up do
    create table(:build_settings, primary_key: false) do
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :executor_idle_minutes, :integer
      timestamps(type: :utc_datetime_usec)
    end

    execute "ALTER TABLE build_settings ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE build_settings FORCE ROW LEVEL SECURITY"

    execute """
    CREATE POLICY org_isolation ON build_settings
      USING (bree_system() OR org_id = bree_org())
      WITH CHECK (bree_system() OR org_id = bree_org())
    """
  end

  def down, do: drop(table(:build_settings))
end
