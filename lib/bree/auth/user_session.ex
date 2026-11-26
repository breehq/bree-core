defmodule Bree.Auth.UserSession do
  @moduledoc "A signed-in client of a user: a rotating access and refresh token pair."
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "user_sessions" do
    field :user_id, :binary_id
    field :client_label, :string
    field :scopes, {:array, :string}
    field :access_hash, :binary, redact: true
    field :access_expires_at, :utc_datetime_usec
    field :refresh_hash, :binary, redact: true
    field :previous_refresh_hash, :binary, redact: true
    field :refresh_expires_at, :utc_datetime_usec
    field :last_used_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec
    timestamps()
  end
end
