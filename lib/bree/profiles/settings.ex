defmodule Bree.Profiles.Settings do
  @moduledoc "The organization's default profile; nil is the built-in `bree`."
  use Bree.Schema

  @primary_key {:org_id, :binary_id, autogenerate: false}

  schema "profile_settings" do
    field :default_profile_id, :binary_id
    timestamps()
  end
end
