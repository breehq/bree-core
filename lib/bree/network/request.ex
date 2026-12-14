defmodule Bree.Network.Request do
  @moduledoc """
  What an agent asked for network access to (ADR 0033): the hosts, ports and
  mode, and its reason. It's the details of an approval of kind
  `network_access` with the same id (ADR 0035), which holds who asked, for
  whom, its status and the decision: `task`, a grant to that agent while its
  task is open, or `baseline`, which added `rule_id` to the organization's
  baseline. `approval` is that approval, when loaded.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: false}

  schema "network_requests" do
    field :org_id, :binary_id
    field :hosts, {:array, :string}
    field :ports, {:array, :integer}
    field :mode, :string
    field :reason, :string
    field :rule_id, :binary_id
    field :approval, :any, virtual: true
    timestamps()
  end
end
