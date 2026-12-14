defmodule Bree.Extensions.Timer do
  @moduledoc "A workflow instance's named timer, or a wait's deadline (`kind` `deadline`, named after the wait)."
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "extension_timers" do
    field :org_id, :binary_id
    field :extension_id, :binary_id
    field :workflow_instance_id, :binary_id
    field :name, :string
    field :kind, :string
    field :fire_at, :utc_datetime_usec
    timestamps()
  end
end
