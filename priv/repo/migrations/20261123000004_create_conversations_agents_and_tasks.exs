defmodule Bree.Repo.Migrations.CreateConversationsAgentsAndTasks do
  use Ecto.Migration

  import Bree.Repo.Isolation

  # ADRs 0019 and 0020: conversations and their front agents, tasks with
  # their own agents in one repository, messages sent to agents as they
  # arrive, runs, agents' events, and the audit log.

  def up do
    create table(:conversations, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :created_by_id, references(:principals, type: :uuid, with: [org_id: :org_id]),
        null: false

      add :title, :string
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:conversations, [:org_id, :id])
    create index(:conversations, [:org_id])

    create table(:agents, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :conversation_id,
          references(:conversations,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          )

      add :kind, :string, null: false
      add :harness, :string, null: false
      add :model, :string
      add :actor_name, :string, null: false
      add :status, :string, null: false
      add :last_error, :text
      add :event_cursor, :bigint, null: false, default: 0
      add :acp_session_id, :string
      add :seq_offset, :integer, null: false, default: 0
      add :previous_actor, :string
      add :next_actor, :string
      add :pending_move, :map
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:agents, [:org_id, :id])
    create unique_index(:agents, [:org_id, :actor_name])

    create unique_index(:agents, [:conversation_id],
             where: "kind = 'front'",
             name: :agents_one_front_per_conversation
           )

    create index(:agents, [:status])

    create table(:tasks, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :conversation_id,
          references(:conversations,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          )

      add :agent_id, references(:agents, type: :uuid, with: [org_id: :org_id]), null: false

      add :requested_by_id, references(:principals, type: :uuid, with: [org_id: :org_id]),
        null: false

      add :repository_id,
          references(:git_repositories, type: :uuid, with: [org_id: :org_id]),
          null: false

      add :ref, :string, null: false
      add :commit, :string, null: false
      add :environment, :string
      add :branch, :string
      add :pull_request, :integer
      add :pull_request_url, :string
      add :title, :string, null: false
      add :intent, :text, null: false
      add :status, :string, null: false
      add :result, :text
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:tasks, [:agent_id])
    create index(:tasks, [:conversation_id])
    create index(:tasks, [:org_id, :repository_id, :branch])
    create index(:tasks, [:org_id, :repository_id, :pull_request])

    create table(:runs, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :agent_id,
          references(:agents, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          null: false

      add :status, :string, null: false
      add :stop_reason, :string
      add :error, :text
      add :started_at, :utc_datetime_usec, null: false
      add :ended_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:runs, [:org_id, :id])
    create index(:runs, [:agent_id, :status])

    create table(:messages, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :conversation_id,
          references(:conversations,
            type: :uuid,
            with: [org_id: :org_id],
            on_delete: :delete_all
          )

      add :agent_id,
          references(:agents, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          null: false

      add :principal_id, references(:principals, type: :uuid, with: [org_id: :org_id]),
        null: false

      add :source, :string, null: false
      add :body, :text, null: false
      add :status, :string, null: false
      add :run_id, references(:runs, type: :uuid, with: [org_id: :org_id])
      add :acp_message_id, :string
      add :error, :text
      add :sent_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:messages, [:org_id, :id])
    create index(:messages, [:conversation_id])
    create index(:messages, [:agent_id])
    create index(:messages, [:agent_id, :status])

    create table(:agent_events, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false

      add :agent_id,
          references(:agents, type: :uuid, with: [org_id: :org_id], on_delete: :delete_all),
          null: false

      add :run_id, references(:runs, type: :uuid, with: [org_id: :org_id])
      add :seq, :bigint, null: false
      add :type, :string, null: false
      add :payload, :map, null: false
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:agent_events, [:agent_id, :seq])

    # Install-level events (sign-ins, sessions, setup codes) have a user and
    # no organization: only system scope sees them.
    create table(:audit_events, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all)
      add :principal_id, references(:principals, type: :uuid, with: [org_id: :org_id])
      add :agent_id, references(:agents, type: :uuid, with: [org_id: :org_id])
      add :user_id, references(:users, type: :uuid)
      add :action, :string, null: false
      add :subject_type, :string
      add :subject_id, :uuid
      add :outcome, :string, null: false
      add :data, :map, null: false, default: %{}
      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:audit_events, [:org_id, :inserted_at])

    for table <- ~w(conversations agents tasks runs messages agent_events audit_events),
        do: org_isolated(table)
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
