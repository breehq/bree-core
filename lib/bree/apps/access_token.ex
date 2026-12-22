defmodule Bree.Apps.AccessToken do
  @moduledoc "An app's access token, stored as its hash."
  use Bree.Schema

  schema "app_access_tokens" do
    field :org_id, :binary_id
    field :app_id, :binary_id
    field :conversation_id, :binary_id
    field :principal_id, :binary_id
    field :token_hash, :binary, redact: true
    field :expires_at, :utc_datetime_usec
    timestamps(updated_at: false)
  end
end
