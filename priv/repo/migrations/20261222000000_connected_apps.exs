defmodule Bree.Repo.Migrations.ConnectedApps do
  use Ecto.Migration

  import Bree.Repo.Isolation

  def up do
    create table(:apps, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid)
      add :name, :string, null: false
      add :jwks_url, :text
      add :jwks, :map
      add :fetched_jwks, :map
      add :jwks_fetched_at, :utc_datetime_usec
      add :jwks_tried_at, :utc_datetime_usec
      add :mcp_url, :text, null: false
      add :profiles, {:array, :string}, null: false, default: []
      add :link_email_domains, {:array, :string}, null: false, default: []
      add :disabled_at, :utc_datetime_usec
      add :created_by_id, references(:users, type: :uuid)
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:apps, [:name])

    create table(:app_accesses, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :app_id, references(:apps, type: :uuid, on_delete: :delete_all), null: false
      add :tools, {:array, :string}, null: false, default: []
      add :tools_without_asking, {:array, :string}, null: false, default: []
      add :unattended_tools, {:array, :string}, null: false, default: []
      add :enabled_by_id, references(:principals, type: :uuid, with: [org_id: :org_id])
      add :enabled_at, :utc_datetime_usec, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:app_accesses, [:org_id, :app_id])

    create table(:app_assertions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :app_id, references(:apps, type: :uuid, on_delete: :delete_all), null: false
      add :jti, :string, null: false
      add :expires_at, :utc_datetime_usec, null: false
    end

    create unique_index(:app_assertions, [:app_id, :jti])
    create index(:app_assertions, [:expires_at])

    alter table(:principals) do
      add :app_id, references(:apps, type: :uuid)
    end

    create unique_index(:principals, [:org_id, :app_id], where: "app_id IS NOT NULL")

    alter table(:conversations) do
      add :app_id, references(:apps, type: :uuid)
      add :app_resource, :string
      add :app_audience, :string
    end

    create unique_index(:conversations, [:org_id, :app_id, :app_resource, :app_audience],
             where: "app_id IS NOT NULL",
             name: :conversations_app_resource_index
           )

    create table(:app_access_tokens, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :app_id, references(:apps, type: :uuid, on_delete: :delete_all), null: false

      add :conversation_id,
          references(:conversations,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :principal_id,
          references(:principals, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          null: false

      add :token_hash, :binary, null: false
      add :expires_at, :utc_datetime_usec, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:app_access_tokens, [:token_hash])
    create index(:app_access_tokens, [:expires_at])

    create table(:app_credentials, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :app_id, references(:apps, type: :uuid, on_delete: :delete_all), null: false

      add :conversation_id,
          references(:conversations,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :principal_id,
          references(:principals, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          null: false

      add :sealed, :binary, null: false
      add :expires_at, :utc_datetime_usec, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:app_credentials, [:conversation_id, :principal_id])
    create index(:app_credentials, [:expires_at])

    create table(:app_links, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :app_id, references(:apps, type: :uuid, on_delete: :delete_all), null: false
      add :user_id, references(:users, type: :uuid, on_delete: :delete_all), null: false
      add :token_hash, :binary, null: false
      add :expires_at, :utc_datetime_usec, null: false
      add :used_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:app_links, [:token_hash])

    org_isolated(:apps)
    instance_readable(:apps)

    for table <- ~w(app_accesses app_assertions app_access_tokens app_credentials app_links),
        do: org_isolated(table)
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
