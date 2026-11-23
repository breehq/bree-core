defmodule Bree.Agents.Event do
  @moduledoc "An event from an agent's runner, stored verbatim with the runner's sequence number."
  use Bree.Schema

  schema "agent_events" do
    field :org_id, :binary_id
    field :agent_id, :binary_id
    field :turn_id, :binary_id
    field :seq, :integer
    field :type, :string
    field :payload, :map
    timestamps(updated_at: false)
  end
end
