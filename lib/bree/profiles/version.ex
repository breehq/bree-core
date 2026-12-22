defmodule Bree.Profiles.Version do
  @moduledoc """
  One published version of a profile: the whole of it. A row never changes,
  which the database enforces.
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
    timestamps(updated_at: false)
  end
end
