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
      add :withdrawn_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:profile_versions, [:profile_id, :number])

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

    create table(:profile_trials, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :profile_id, references(:profiles, type: :uuid, on_delete: :delete_all), null: false
      add :version_id, references(:profile_versions, type: :uuid), null: false
      add :active_version_id, references(:profile_versions, type: :uuid)
      add :tools, {:array, :string}, null: false, default: []
      add :cases, {:array, :map}, null: false, default: []
      add :created_by_id, :uuid, null: false
      add :expires_at, :utc_datetime_usec, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create index(:profile_trials, [:org_id, :profile_id])

    alter table(:conversations) do
      add :trial_id, references(:profile_trials, type: :uuid, on_delete: :delete_all)
      add :trial_version_id, references(:profile_versions, type: :uuid)
    end

    drop index(:conversations, [:org_id], name: :conversations_app_resource_index)

    create unique_index(:conversations, [:org_id, :app_id, :app_resource, :app_audience],
             where: "app_id IS NOT NULL AND trial_id IS NULL",
             name: :conversations_app_resource_index
           )

    create unique_index(
             :conversations,
             [:org_id, :app_id, :trial_id, :trial_version_id, :app_resource, :app_audience],
             where: "app_id IS NOT NULL AND trial_id IS NOT NULL",
             name: :conversations_app_trial_index
           )

    alter table(:messages) do
      add :context, :text
    end

    alter table(:agents) do
      add :profile_version_id, references(:profile_versions, type: :uuid)
      add :next_profile_version_id, references(:profile_versions, type: :uuid)
      add :owes_background, :boolean, null: false, default: false
      add :trial_tools, {:array, :string}
    end

    alter table(:runs) do
      add :profile_version_id, references(:profile_versions, type: :uuid)
    end

    org_isolated(:profiles)
    instance_readable(:profiles)
    org_isolated(:profile_versions)
    instance_readable(:profile_versions)

    for table <- ~w(profile_additions profile_settings slack_channel_profiles profile_trials),
        do: org_isolated(table)
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
