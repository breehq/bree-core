defmodule Bree.Repo.Migrations.CreateGit do
  use Ecto.Migration

  import Bree.Repo.Isolation

  # ADR 0017: the install's git apps and webhook deliveries, people's provider
  # tokens, and organizations' connections and repositories.

  def up do
    create table(:git_apps, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :provider, :string, null: false
      add :host, :string, null: false
      add :app_id, :string, null: false
      add :slug, :string, null: false
      add :name, :string, null: false
      add :client_id, :string, null: false
      add :owner, :string, null: false
      add :html_url, :string, null: false
      add :created_by_id, references(:users, type: :uuid), null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:git_apps, [:provider, :host])

    create table(:git_webhook_deliveries, primary_key: false) do
      add :provider, :string, primary_key: true
      add :delivery_id, :string, primary_key: true
      add :event, :string, null: false
      add :received_at, :utc_datetime_usec, null: false
    end

    create table(:user_provider_tokens, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :user_id, references(:users, type: :uuid, on_delete: :delete_all), null: false
      add :provider, :string, null: false
      add :host, :string, null: false
      add :keyring, :string, null: false
      add :access, :binary, null: false
      add :access_expires_at, :utc_datetime_usec
      add :refresh, :binary
      add :refresh_expires_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:user_provider_tokens, [:user_id, :provider, :host])

    create table(:git_connections, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :provider, :string, null: false
      add :host, :string, null: false
      add :external_id, :string, null: false
      add :account, :string, null: false

      add :created_by_id, references(:principals, type: :uuid, with: [org_id: :org_id]),
        null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:git_connections, [:org_id, :id])
    # One organization per installation.
    create unique_index(:git_connections, [:provider, :host, :external_id])

    create table(:git_repositories, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :connection_id,
          references(:git_connections,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :provider, :string, null: false
      add :host, :string, null: false
      add :external_id, :string, null: false
      add :path, :string, null: false
      add :default_branch, :string, null: false
      add :push_branches, {:array, :string}, null: false, default: ["bree/*"]
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:git_repositories, [:org_id, :id])
    create unique_index(:git_repositories, [:org_id, :provider, :host, :external_id])
    create unique_index(:git_repositories, [:org_id, :provider, :host, :path])

    for table <- ~w(git_apps git_webhook_deliveries user_provider_tokens), do: system_only(table)
    for table <- ~w(git_connections git_repositories), do: org_isolated(table)
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
