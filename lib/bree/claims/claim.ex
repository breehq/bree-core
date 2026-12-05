defmodule Bree.Claims.Claim do
  @moduledoc """
  Which core instance owns a coordinator (ADR 0028), and at what epoch.
  `kind` and `key` name the coordinator: an `agent`, a `slack_thread`, a
  `build` or a `warm` stage. A claim nobody holds keeps its last epoch, with
  no instance.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "coordinator_claims" do
    field :kind, :string, primary_key: true
    field :key, :string, primary_key: true
    field :org_id, :binary_id
    field :instance_id, :binary_id
    field :epoch, :integer
    timestamps(type: :utc_datetime_usec)
  end
end
