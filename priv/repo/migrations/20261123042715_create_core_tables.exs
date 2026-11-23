defmodule Bree.Repo.Migrations.CreateCoreTables do
  use Ecto.Migration

  def change do
    create table(:organizations, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :name, :string, null: false
      add :slug, :string, null: false
      add :atespace, :string, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:organizations, [:slug])
    create unique_index(:organizations, [:atespace])

    create table(:principals, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :kind, :string, null: false
      add :handle, :string, null: false
      add :name, :string, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:principals, [:org_id, :handle])

    create table(:api_tokens, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :principal_id, references(:principals, type: :uuid, on_delete: :delete_all), null: false
      add :name, :string, null: false
      add :token_hash, :binary, null: false
      add :last_used_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:api_tokens, [:token_hash])

    create table(:conversations, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :created_by_id, references(:principals, type: :uuid), null: false
      add :title, :string
      timestamps(type: :utc_datetime_usec)
    end

    create index(:conversations, [:org_id])

    create table(:agents, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :conversation_id, references(:conversations, type: :uuid, on_delete: :delete_all),
        null: false

      add :kind, :string, null: false
      add :harness, :string, null: false
      add :model, :string
      add :actor_name, :string, null: false
      add :status, :string, null: false
      add :last_error, :text
      add :event_cursor, :bigint, null: false, default: 0
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:agents, [:org_id, :actor_name])

    create unique_index(:agents, [:conversation_id],
             where: "kind = 'front'",
             name: :agents_one_front_per_conversation
           )

    create index(:agents, [:status])

    create table(:tasks, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :conversation_id, references(:conversations, type: :uuid, on_delete: :delete_all),
        null: false

      add :agent_id, references(:agents, type: :uuid), null: false
      add :requested_by_id, references(:principals, type: :uuid), null: false
      add :title, :string, null: false
      add :intent, :text, null: false
      add :status, :string, null: false
      add :result, :text
      timestamps(type: :utc_datetime_usec)
    end

    create index(:tasks, [:conversation_id])
    create unique_index(:tasks, [:agent_id])

    create table(:messages, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :conversation_id, references(:conversations, type: :uuid, on_delete: :delete_all),
        null: false

      add :agent_id, references(:agents, type: :uuid, on_delete: :delete_all), null: false
      add :principal_id, references(:principals, type: :uuid), null: false
      add :source, :string, null: false
      add :body, :text, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:messages, [:conversation_id])
    create index(:messages, [:agent_id])

    create table(:turns, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :agent_id, references(:agents, type: :uuid, on_delete: :delete_all), null: false
      add :message_id, references(:messages, type: :uuid), null: false
      add :principal_id, references(:principals, type: :uuid), null: false
      add :status, :string, null: false
      add :stop_reason, :string
      add :error, :text
      add :started_at, :utc_datetime_usec
      add :completed_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create index(:turns, [:agent_id, :status])

    create table(:agent_events, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :agent_id, references(:agents, type: :uuid, on_delete: :delete_all), null: false
      add :turn_id, references(:turns, type: :uuid)
      add :seq, :bigint, null: false
      add :type, :string, null: false
      add :payload, :map, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:agent_events, [:agent_id, :seq])

    create table(:audit_events, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :principal_id, references(:principals, type: :uuid)
      add :agent_id, references(:agents, type: :uuid)
      add :action, :string, null: false
      add :subject_type, :string
      add :subject_id, :uuid
      add :outcome, :string, null: false
      add :data, :map, null: false, default: %{}
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:audit_events, [:org_id, :inserted_at])
  end
end
