defmodule Bree.Tools.Context do
  @moduledoc "Who is calling a tool: the agent, its organization and, when known, the turn's principal."

  alias Bree.Accounts.{Organization, Principal}
  alias Bree.Agents.Agent

  @enforce_keys [:agent, :org]
  defstruct [:agent, :org, :principal]

  @type t :: %__MODULE__{agent: Agent.t(), org: Organization.t(), principal: Principal.t() | nil}
end
