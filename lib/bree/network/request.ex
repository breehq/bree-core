defmodule Bree.Network.Request do
  @moduledoc """
  An agent's request for network access, and its outcome (ADR 0033). `pending`
  until someone decides or it expires; then `approved`, `declined`, `expired`,
  or `ended` when its task ended first. Approved with `scope` `task`, it's a
  grant to that agent while its task is open; with `baseline`, it added
  `rule_id` to the organization's baseline. `context` is what the agent was
  doing when it asked, kept for the people deciding.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "network_requests" do
    field :org_id, :binary_id
    field :agent_id, :binary_id
    field :task_id, :binary_id
    field :principal_id, :binary_id
    field :hosts, {:array, :string}
    field :ports, {:array, :integer}
    field :mode, :string
    field :reason, :string
    field :context, :map, default: %{}
    field :status, :string
    field :scope, :string
    field :rule_id, :binary_id
    field :decided_by_id, :binary_id
    field :decided_at, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec
    timestamps()
  end
end
