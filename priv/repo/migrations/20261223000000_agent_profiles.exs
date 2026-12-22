defmodule Bree.Repo.Migrations.AgentProfiles do
  use Ecto.Migration

  import Bree.Repo.Isolation

  def up do
    create table(:profiles, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all)
      add :app_id, references(:apps, type: :uuid, on_delete: :delete_all)
      add :name, :string, null: false
      add :latest_version, :integer, null: false, default: 0
      add :active_version_id, :uuid
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:profiles, [:org_id, :name],
             where: "app_id IS NULL",
             name: :profiles_org_name_index
           )

    create unique_index(:profiles, [:app_id, :name], where: "app_id IS NOT NULL")

    create table(:profile_versions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all)
      add :profile_id, references(:profiles, type: :uuid, on_delete: :delete_all), null: false
      add :number, :integer, null: false
      add :display_name, :string, null: false
      add :instructions, :text, null: false
      add :procedures, {:array, :map}, null: false, default: []
      add :tools, {:array, :string}
      add :model, :string
      add :delegates, :boolean, null: false, default: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:profile_versions, [:profile_id, :number])

    execute """
    CREATE FUNCTION bree_unchangeable() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      RAISE EXCEPTION 'rows of % never change', TG_TABLE_NAME;
    END
    $$
    """

    execute """
    CREATE TRIGGER profile_versions_unchangeable BEFORE UPDATE ON profile_versions
    FOR EACH ROW EXECUTE FUNCTION bree_unchangeable()
    """

    create table(:profile_additions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :profile_id, references(:profiles, type: :uuid, on_delete: :delete_all), null: false
      add :text, :text, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:profile_additions, [:org_id, :profile_id])

    create table(:profile_settings, primary_key: false) do
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :default_profile_id, references(:profiles, type: :uuid, on_delete: :nilify_all)
      timestamps(type: :utc_datetime_usec)
    end

    create table(:slack_channel_profiles, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :channel, :string, null: false
      add :profile_id, references(:profiles, type: :uuid, on_delete: :delete_all)
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:slack_channel_profiles, [:org_id, :channel])

    alter table(:messages) do
      add :context, :text
    end

    alter table(:agents) do
      add :profile_version_id, references(:profile_versions, type: :uuid)
    end

    org_isolated(:profiles)
    instance_readable(:profiles)
    org_isolated(:profile_versions)
    instance_readable(:profile_versions)

    for table <- ~w(profile_additions profile_settings slack_channel_profiles),
        do: org_isolated(table)
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
