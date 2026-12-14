defmodule Bree.Extensions.WorkflowInstance do
  @moduledoc """
  A workflow instance (ADR 0030): an extension's state for one entity, with one
  delivery at a time under a lease. `created` is false until its first
  handler accepts it. It's idle from `last_delivery_at` while nothing is
  queued, waited for or leased (ADR 0034); `state_bytes` is its state's size.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "extension_workflow_instances" do
    field :org_id, :binary_id
    field :extension_id, :binary_id
    field :type, :string
    field :key, :string
    field :status, :string, default: "active"
    field :created, :boolean, default: false
    field :state, :map
    field :state_version, :integer
    field :written_by_id, :binary_id
    field :lease_attempt, :integer, default: 0
    field :lease_token_hash, :binary, redact: true
    field :lease_delivery_id, :binary_id
    field :lease_hops, :integer, default: 0
    field :lease_expires_at, :utc_datetime_usec
    field :parked_reason, :string
    field :parked_at, :utc_datetime_usec
    field :done_at, :utc_datetime_usec
    field :last_delivery_at, :utc_datetime_usec, read_after_writes: true
    field :state_bytes, :integer, default: 0
    timestamps()
  end

  def statuses, do: ~w(active parked done)
end
