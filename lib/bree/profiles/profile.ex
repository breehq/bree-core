defmodule Bree.Profiles.Profile do
  @moduledoc """
  A named agent profile (ADR 0040): an organization's own, or a connected
  app's (`app_id`), whose `org_id` is the app's, nil for an instance app.
  `active_version_id` is the version new conversations get.
  """
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "profiles" do
    field :org_id, :binary_id
    field :app_id, :binary_id
    field :name, :string
    field :latest_version, :integer, default: 0
    field :active_version_id, :binary_id
    timestamps()
  end
end
