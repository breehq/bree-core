defmodule Bree.Git.UserToken do
  @moduledoc false
  use Bree.Schema

  schema "user_provider_tokens" do
    field :user_id, :binary_id
    field :provider, :string
    field :host, :string
    field :keyring, :string
    field :access, :binary, redact: true
    field :access_expires_at, :utc_datetime_usec
    field :refresh, :binary, redact: true
    field :refresh_expires_at, :utc_datetime_usec
    timestamps()
  end
end
