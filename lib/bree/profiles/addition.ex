defmodule Bree.Profiles.Addition do
  @moduledoc "What an organization adds to a connected app's profile."
  use Bree.Schema

  schema "profile_additions" do
    field :org_id, :binary_id
    field :profile_id, :binary_id
    field :text, :string
    timestamps()
  end
end
