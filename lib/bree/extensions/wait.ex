defmodule Bree.Extensions.Wait do
  @moduledoc "A temporary subscription a workflow instance registered: consumed by its first match, or expired at its deadline."
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "extension_waits" do
    field :org_id, :binary_id
    field :extension_id, :binary_id
    field :workflow_instance_id, :binary_id
    field :name, :string
    field :source, :string
    field :type, :string
    field :actions, {:array, :string}
    field :connector, :string
    field :match_path, :string
    field :match_value, :string
    field :match, :map
    field :where, :map, default: %{}
    field :from_seq, :integer
    field :deadline_at, :utc_datetime_usec
    timestamps()
  end
end
