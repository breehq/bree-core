defmodule Bree.Auth.SetupCode do
  @moduledoc false
  use Bree.Schema

  schema "setup_codes" do
    field :code_hash, :binary, redact: true
    field :expires_at, :utc_datetime_usec
    field :used_at, :utc_datetime_usec
    field :used_by_id, :binary_id
    timestamps(updated_at: false)
  end
end
