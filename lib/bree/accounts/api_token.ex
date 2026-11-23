defmodule Bree.Accounts.ApiToken do
  @moduledoc false
  use Bree.Schema

  schema "api_tokens" do
    field :org_id, :binary_id
    field :principal_id, :binary_id
    field :name, :string
    field :token_hash, :binary, redact: true
    field :last_used_at, :utc_datetime_usec
    timestamps()
  end
end
