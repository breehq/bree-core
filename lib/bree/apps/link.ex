defmodule Bree.Apps.Link do
  @moduledoc "A one-use account link, stored as its hash."
  use Bree.Schema

  schema "app_links" do
    field :org_id, :binary_id
    field :app_id, :binary_id
    field :user_id, :binary_id
    field :token_hash, :binary, redact: true
    field :expires_at, :utc_datetime_usec
    field :used_at, :utc_datetime_usec
    timestamps(updated_at: false)
  end
end
