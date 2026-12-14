defmodule Bree.Agents.Lookup do
  @moduledoc "Resolves a sandbox to the agent that runs in it."

  import Ecto.Query
  alias Bree.Repo
  alias Bree.Accounts.Organization
  alias Bree.Agents.Agent

  @doc """
  Returns `{agent, org}` for the live agent behind `atespace/sandbox_name`, or
  nil. An agent is also behind the sandbox it is moving into.
  """
  @spec by_sandbox(String.t(), String.t()) :: {Agent.t(), Organization.t()} | nil
  def by_sandbox(atespace, sandbox_name) when is_binary(atespace) and is_binary(sandbox_name) do
    Repo.system(fn ->
      Repo.one(
        from a in Agent,
          join: o in Organization,
          on: o.id == a.org_id,
          where:
            o.atespace == ^atespace and
              (a.sandbox_name == ^sandbox_name or a.next_sandbox == ^sandbox_name),
          select: {a, o}
      )
    end)
  end
end
