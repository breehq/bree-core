defmodule Bree.Agents.Lookup do
  @moduledoc "Resolves a Substrate actor to the agent that runs in it."

  import Ecto.Query
  alias Bree.Repo
  alias Bree.Accounts.Organization
  alias Bree.Agents.Agent

  @doc """
  Returns `{agent, org}` for the live agent behind `atespace/actor_name`, or
  nil. An agent is also behind the sandbox it is moving into.
  """
  @spec by_actor(String.t(), String.t()) :: {Agent.t(), Organization.t()} | nil
  def by_actor(atespace, actor_name) when is_binary(atespace) and is_binary(actor_name) do
    Repo.system(fn ->
      Repo.one(
        from a in Agent,
          join: o in Organization,
          on: o.id == a.org_id,
          where:
            o.atespace == ^atespace and
              (a.actor_name == ^actor_name or a.next_actor == ^actor_name) and
              a.status != "deleted",
          select: {a, o}
      )
    end)
  end
end
