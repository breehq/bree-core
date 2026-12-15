defmodule Bree.Repo.Migrations.ToolCallAsks do
  use Ecto.Migration

  import Bree.Repo.Isolation

  def up do
    create table(:tool_call_asks, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all), null: false
      add :call_key, :string, null: false
      add :run_status, :string
      add :result, :binary
      add :started_at, :utc_datetime_usec
      add :finished_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create index(:tool_call_asks, [:call_key])
    create index(:tool_call_asks, [:finished_at], where: "result IS NOT NULL")

    execute("""
    ALTER TABLE tool_call_asks ADD CONSTRAINT tool_call_asks_approval_fkey
      FOREIGN KEY (org_id, id) REFERENCES approvals (org_id, id) ON DELETE CASCADE
    """)

    org_isolated("tool_call_asks")

    flush()
    repo().query!("SELECT set_config('bree.system', 'on', true)")

    # Asks from before have no key a retry could match.
    repo().query!("""
    INSERT INTO tool_call_asks (id, org_id, call_key, run_status, inserted_at, updated_at)
    SELECT id, org_id, 'none:' || id::text,
      CASE WHEN status = 'approved' THEN 'done' END, inserted_at, updated_at
    FROM approvals WHERE kind = 'tool_call'
    """)
  end

  def down do
    drop table(:tool_call_asks)
  end
end
