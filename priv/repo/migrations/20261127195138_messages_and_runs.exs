defmodule Bree.Repo.Migrations.MessagesAndRuns do
  use Ecto.Migration

  # ADR 0020: messages are sent to agents as they arrive, and runs replace
  # turns. Task agents have no conversation; a task may have an origin one.
  # Agents on the v0 runner can't be resumed, so they and their work go.

  def up do
    execute "SET LOCAL bree.system = 'on'"
    execute "DELETE FROM agent_events"
    execute "DELETE FROM tasks"
    execute "DELETE FROM turns"
    execute "DELETE FROM messages"
    execute "UPDATE agents SET status = 'deleted'"

    alter table(:agent_events) do
      remove :turn_id
    end

    drop table(:turns)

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

    alter table(:agent_events) do
      add :run_id, references(:runs, type: :uuid, with: [org_id: :org_id])
    end

    alter table(:messages) do
      remove :reply_to_id
      add :status, :string, null: false
      add :run_id, references(:runs, type: :uuid, with: [org_id: :org_id])
      add :acp_message_id, :string
      add :error, :text
      add :sent_at, :utc_datetime_usec
    end

    create index(:messages, [:agent_id, :status])
    execute "ALTER TABLE messages ALTER COLUMN conversation_id DROP NOT NULL"
    execute "ALTER TABLE agents ALTER COLUMN conversation_id DROP NOT NULL"
    execute "ALTER TABLE tasks ALTER COLUMN conversation_id DROP NOT NULL"

    alter table(:agents) do
      add :acp_session_id, :string
    end

    execute "ALTER TABLE runs ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE runs FORCE ROW LEVEL SECURITY"

    execute """
    CREATE POLICY org_isolation ON runs
      USING (bree_system() OR org_id = bree_org())
      WITH CHECK (bree_system() OR org_id = bree_org())
    """
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
