defmodule Bree.Tools.Context do
  @moduledoc """
  Who is calling a tool: the agent, its organization, the repository its task
  works in, and the person it acts for: the sender of its latest message.
  """

  alias Bree.Accounts.{Organization, Principal}
  alias Bree.Agents.Agent

  @enforce_keys [:agent, :org]
  defstruct [:agent, :org, :principal, :repository]

  @type t :: %__MODULE__{
          agent: Agent.t(),
          org: Organization.t(),
          principal: Principal.t() | nil,
          repository: Bree.Git.Repository.t() | nil
        }
end
