defmodule Bree.Repo.Guard do
  @moduledoc """
  Whether Postgres can enforce organization isolation (ADR 0009): the core's
  role must be subject to row-level security, and every table with an
  `org_id` must have it enabled and forced. `check!/0` raises when it can't.
  """

  alias Bree.Repo.Postgres, as: Pg

  def check! do
    %{rows: [[user, super?, bypass?]]} =
      Pg.query!(
        "SELECT rolname, rolsuper, rolbypassrls FROM pg_roles WHERE rolname = current_user",
        [],
        log: false
      )

    if super? or bypass?,
      do:
        raise("database role #{user} bypasses row-level security; connect as a role that doesn't")

    %{rows: unprotected} =
      Pg.query!(
        """
        SELECT c.relname FROM pg_class c
          JOIN pg_namespace n ON n.oid = c.relnamespace
          JOIN pg_attribute a ON a.attrelid = c.oid AND a.attname = 'org_id' AND NOT a.attisdropped
          WHERE n.nspname = current_schema() AND c.relkind IN ('r', 'p')
            AND NOT (c.relrowsecurity AND c.relforcerowsecurity
                     AND EXISTS (SELECT 1 FROM pg_policy p WHERE p.polrelid = c.oid))
        """,
        [],
        log: false
      )

    if unprotected != [],
      do:
        raise(
          "tables without forced row-level security: #{Enum.join(List.flatten(unprotected), ", ")}"
        )

    :ok
  end
end
