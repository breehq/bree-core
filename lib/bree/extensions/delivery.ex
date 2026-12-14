defmodule Bree.Extensions.Delivery do
  @moduledoc """
  One thing for a workflow instance to handle: an event its subscription or wait matched,
  a timer, a wait's deadline, an event another workflow instance emitted, or
  the final delivery before an idle workflow instance ends (`idle`). `dedupe`
  makes routing it twice harmless.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "extension_deliveries" do
    field :position, :integer, read_after_writes: true
    field :org_id, :binary_id
    field :extension_id, :binary_id
    field :workflow_instance_id, :binary_id
    field :kind, :string
    field :dedupe, :string
    field :event_id, :binary_id
    field :event_seq, :integer
    field :subscription, :string
    field :wait, :string
    field :timer, :string
    field :payload, :map
    field :status, :string, default: "pending"
    field :attempts, :integer, default: 0
    field :available_at, :utc_datetime_usec
    field :last_error, :string
    field :version_id, :binary_id
    field :summary, :map
    field :started_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    timestamps()
  end

  def kinds, do: ~w(event wait wait_expired timer emitted installed idle)
  def statuses, do: ~w(pending done failed skipped)
end
