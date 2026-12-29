defmodule Bree.Repo.Isolation do
  @moduledoc """
  Row-level security for migrations (ADR 0009): a table is visible only to
  the organization a transaction declares, or to system scope.
  """

  import Ecto.Migration, only: [execute: 1]

  @doc "Rows are visible to their organization, named by `column`, and to system scope."
  def org_isolated(table, column \\ "org_id") do
    force(table)

    execute("""
    CREATE POLICY org_isolation ON #{table}
      USING (bree_system() OR #{column} = bree_org())
      WITH CHECK (bree_system() OR #{column} = bree_org())
    """)
  end

  @doc "Also lets any organization read the rows that have none, beside `org_isolated`."
  def instance_readable(table) do
    execute("CREATE POLICY instance_readable ON #{table} FOR SELECT USING (org_id IS NULL)")
  end

  @doc "Install-level rows, visible to system scope only."
  def system_only(table) do
    force(table)

    execute(
      "CREATE POLICY system_only ON #{table} USING (bree_system()) WITH CHECK (bree_system())"
    )
  end

  defp force(table) do
    execute("ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY")
    execute("ALTER TABLE #{table} FORCE ROW LEVEL SECURITY")
  end
end
