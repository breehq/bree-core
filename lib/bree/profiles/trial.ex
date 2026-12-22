defmodule Bree.Profiles.Trial do
  @moduledoc """
  An owner's side by side look at a profile's version and its active one (ADR
  0040). For an app's profile it is also, until it expires, what lets the
  app's assertions name either version.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "profile_trials" do
    field :org_id, :binary_id
    field :profile_id, :binary_id
    field :version_id, :binary_id
    field :active_version_id, :binary_id
    field :tools, {:array, :string}, default: []
    field :cases, {:array, :map}, default: []
    field :created_by_id, :binary_id
    field :expires_at, :utc_datetime_usec
    timestamps()
  end
end
