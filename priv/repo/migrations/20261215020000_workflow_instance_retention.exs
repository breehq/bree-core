defmodule Bree.Repo.Migrations.WorkflowInstanceRetention do
  use Ecto.Migration

  import Bree.Repo.Isolation

  # ADR 0034: idle workflow instances expire, and each extension has ceilings
  # on its workflow instances and their state.

  def up do
    alter table(:extension_workflow_instances) do
      add :last_delivery_at, :utc_datetime_usec
      add :state_bytes, :integer, null: false, default: 0
    end

    # Row-level security hides every organization's rows outside system scope.
    execute("SELECT set_config('bree.system', 'on', true)")

    execute("""
    UPDATE extension_workflow_instances a SET
      last_delivery_at = COALESCE(
        (SELECT max(d.finished_at) FROM extension_deliveries d WHERE d.workflow_instance_id = a.id),
        a.updated_at),
      state_bytes = COALESCE(octet_length(a.state::text), 0)
    """)

    execute("""
    ALTER TABLE extension_workflow_instances
      ALTER COLUMN last_delivery_at SET NOT NULL,
      ALTER COLUMN last_delivery_at SET DEFAULT (now() at time zone 'utc')
    """)

    create index(:extension_workflow_instances, [:extension_id, :last_delivery_at],
             where: "status = 'active'",
             name: :extension_workflow_instances_active_last_delivery_index
           )

    alter table(:extensions) do
      add :max_workflow_instances, :integer
      add :max_state_bytes, :bigint
      add :limit_level, :string, null: false, default: "ok"
    end

    create table(:extension_settings, primary_key: false) do
      add :org_id, references(:organizations, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :idle_expiry_days, :integer
      timestamps(type: :utc_datetime_usec)
    end

    org_isolated(:extension_settings)
  end

  def down, do: raise(Ecto.MigrationError, "irreversible")
end
