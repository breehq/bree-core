defmodule Bree.Repo.Migrations.EnforceOrganizationIsolation do
  use Ecto.Migration

  # ADR 0009: references can't cross organizations, and rows are visible only to
  # the organization (or system scope) a transaction declares.

  @referenced ~w(principals conversations agents messages turns)a

  @references [
    {:api_tokens, :principal_id, :principals, :cascade},
    {:conversations, :created_by_id, :principals, nil},
    {:agents, :conversation_id, :conversations, :cascade},
    {:tasks, :conversation_id, :conversations, :cascade},
    {:tasks, :agent_id, :agents, nil},
    {:tasks, :requested_by_id, :principals, nil},
    {:messages, :conversation_id, :conversations, :cascade},
    {:messages, :agent_id, :agents, :cascade},
    {:messages, :principal_id, :principals, nil},
    {:turns, :agent_id, :agents, :cascade},
    {:turns, :message_id, :messages, nil},
    {:turns, :principal_id, :principals, nil},
    {:agent_events, :agent_id, :agents, :cascade},
    {:agent_events, :turn_id, :turns, nil},
    {:audit_events, :principal_id, :principals, nil},
    {:audit_events, :agent_id, :agents, nil}
  ]

  @tenant_tables ~w(principals api_tokens conversations agents tasks messages turns agent_events audit_events)

  def up do
    for table <- @referenced, do: create(unique_index(table, [:org_id, :id]))

    for {table, column, ref, on_delete} <- @references do
      execute """
      ALTER TABLE #{table}
        DROP CONSTRAINT #{table}_#{column}_fkey,
        ADD CONSTRAINT #{table}_#{column}_fkey FOREIGN KEY (org_id, #{column})
          REFERENCES #{ref} (org_id, id)#{if on_delete == :cascade, do: " ON DELETE CASCADE"}
      """
    end

    execute """
    CREATE FUNCTION bree_org() RETURNS uuid LANGUAGE sql STABLE
      AS $$ SELECT nullif(current_setting('bree.org_id', true), '')::uuid $$
    """

    execute """
    CREATE FUNCTION bree_system() RETURNS boolean LANGUAGE sql STABLE
      AS $$ SELECT coalesce(current_setting('bree.system', true), '') = 'on' $$
    """

    secure("organizations", "id")
    for table <- @tenant_tables, do: secure(table, "org_id")
  end

  def down do
    for table <- ["organizations" | @tenant_tables] do
      execute "DROP POLICY org_isolation ON #{table}"
      execute "ALTER TABLE #{table} NO FORCE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} DISABLE ROW LEVEL SECURITY"
    end

    execute "DROP FUNCTION bree_system()"
    execute "DROP FUNCTION bree_org()"

    for {table, column, ref, on_delete} <- @references do
      execute """
      ALTER TABLE #{table}
        DROP CONSTRAINT #{table}_#{column}_fkey,
        ADD CONSTRAINT #{table}_#{column}_fkey FOREIGN KEY (#{column})
          REFERENCES #{ref} (id)#{if on_delete == :cascade, do: " ON DELETE CASCADE"}
      """
    end

    for table <- @referenced, do: drop(unique_index(table, [:org_id, :id]))
  end

  defp secure(table, column) do
    execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"

    execute """
    CREATE POLICY org_isolation ON #{table}
      USING (bree_system() OR #{column} = bree_org())
      WITH CHECK (bree_system() OR #{column} = bree_org())
    """
  end
end
