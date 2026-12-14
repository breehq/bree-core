defmodule Bree.Extensions.Extension do
  @moduledoc """
  An organization's extension: its name is its identity; it acts as its own
  principal. `max_workflow_instances` and `max_state_bytes` are an owner's
  ceilings (nil is the default, ADR 0034), and `limit_level` how close it is
  to them (`ok`, `warning` or `reached`).
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "extensions" do
    field :org_id, :binary_id
    field :name, :string
    field :principal_id, :binary_id
    field :status, :string, default: "active"
    field :paused_reason, :string
    field :active_version_id, :binary_id
    field :max_workflow_instances, :integer
    field :max_state_bytes, :integer
    field :limit_level, :string, default: "ok"
    timestamps()
  end

  def statuses, do: ~w(active paused)
end
