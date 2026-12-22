defmodule Bree.Profiles.Version do
  @moduledoc """
  One published version of a profile: the whole of it. What it says never
  changes: nothing updates it but `withdrawn_at`.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "profile_versions" do
    field :org_id, :binary_id
    field :profile_id, :binary_id
    field :number, :integer
    field :display_name, :string
    field :instructions, :string
    field :procedures, {:array, :map}, default: []
    field :tools, {:array, :string}
    field :model, :string
    field :delegates, :boolean, default: false
    field :withdrawn_at, :utc_datetime_usec
    timestamps(updated_at: false)
  end
end
