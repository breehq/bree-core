defmodule Bree.Repo.Migrations.CreateSlack do
  use Ecto.Migration

  import Bree.Repo.Isolation

  # ADR 0024: the install's Slack app, organizations' workspaces, and the
  # threads, messages and posts that tie Slack to conversations.

  def up do
    create table(:slack_apps, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :app_id, :string, null: false
      add :client_id, :string, null: false
      add :name, :string, null: false
      add :created_by_id, references(:users, type: :uuid), null: false
      timestamps(type: :utc_datetime_usec)
    end

    # One app per install.
    create unique_index(:slack_apps, ["(true)"], name: :slack_apps_one)

    create table(:slack_connections, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :team_id, :string, null: false
      add :team_name, :string, null: false
      add :app_id, :string, null: false
      add :bot_user_id, :string, null: false
      add :status, :string, null: false
      add :keyring, :string, null: false
      add :bot_token, :binary, null: false
      add :bot_token_expires_at, :utc_datetime_usec
      add :refresh_token, :binary

      add :installed_by_id, references(:principals, type: :uuid, with: [org_id: :org_id]),
        null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:slack_connections, [:org_id, :id])
    # A workspace belongs to one organization.
    create unique_index(:slack_connections, [:team_id])

    create table(:slack_threads, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :connection_id,
          references(:slack_connections,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :conversation_id,
          references(:conversations,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :channel, :string, null: false
      add :channel_type, :string, null: false
      add :thread_ts, :string, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:slack_threads, [:org_id, :id])
    create unique_index(:slack_threads, [:connection_id, :channel, :thread_ts])
    create unique_index(:slack_threads, [:conversation_id])

    create table(:slack_messages, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :connection_id,
          references(:slack_connections,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :channel, :string, null: false
      add :ts, :string, null: false
      add :thread_ts, :string
      add :slack_user, :string
      add :status, :string, null: false
      add :event, :map
      add :attempts, :integer, null: false, default: 0
      add :principal_id, references(:principals, type: :uuid, with: [org_id: :org_id])
      add :message_id, references(:messages, type: :uuid, with: [org_id: :org_id])
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:slack_messages, [:connection_id, :channel, :ts])
    create index(:slack_messages, [:message_id])
    create index(:slack_messages, [:status], where: "status = 'received'")

    create table(:slack_posts, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :thread_id,
          references(:slack_threads,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          ),
          null: false

      add :kind, :string, null: false
      add :subject_id, :uuid, null: false
      add :ts, :string
      add :status, :string, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:slack_posts, [:kind, :subject_id])

    alter table(:messages) do
      add :addressed, :boolean, null: false, default: true
    end

    system_only("slack_apps")

    for table <- ~w(slack_connections slack_threads slack_messages slack_posts),
        do: org_isolated(table)
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
