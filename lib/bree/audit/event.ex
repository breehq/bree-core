defmodule Bree.Audit.Event do
  @moduledoc false
  use Bree.Schema

  schema "audit_events" do
    field :org_id, :binary_id
    field :principal_id, :binary_id
    field :user_id, :binary_id
    field :agent_id, :binary_id
    field :action, :string
    field :subject_type, :string
    field :subject_id, :binary_id
    field :outcome, :string
    field :data, :map, default: %{}
    timestamps(updated_at: false)
  end
end
