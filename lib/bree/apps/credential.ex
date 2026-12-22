defmodule Bree.Apps.Credential do
  @moduledoc "The credential an app delegated for one person in one conversation, sealed."
  use Bree.Schema

  schema "app_credentials" do
    field :org_id, :binary_id
    field :app_id, :binary_id
    field :conversation_id, :binary_id
    field :principal_id, :binary_id
    field :sealed, :binary, redact: true
    field :expires_at, :utc_datetime_usec
    timestamps()
  end
end
