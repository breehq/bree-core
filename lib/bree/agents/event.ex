defmodule Bree.Agents.Event do
  @moduledoc "An entry of an agent's runner log, stored verbatim with its sequence number, in the run it belongs to."
  use Bree.Schema

  schema "agent_events" do
    field :org_id, :binary_id
    field :agent_id, :binary_id
    field :run_id, :binary_id
    field :seq, :integer
    field :type, :string
    field :payload, :map
    timestamps(updated_at: false)
  end
end
