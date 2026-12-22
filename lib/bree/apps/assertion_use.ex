defmodule Bree.Apps.AssertionUse do
  @moduledoc "A spent assertion id, unique per app, kept until the assertion expires."
  use Bree.Schema

  schema "app_assertions" do
    field :org_id, :binary_id
    field :app_id, :binary_id
    field :jti, :string
    field :expires_at, :utc_datetime_usec
  end
end
