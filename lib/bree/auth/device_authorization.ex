defmodule Bree.Auth.DeviceAuthorization do
  @moduledoc "A pending CLI sign-in (RFC 8628): a device code the CLI holds and a user code a person approves."
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "device_authorizations" do
    field :device_code_hash, :binary, redact: true
    field :user_code, :string
    field :client_label, :string
    field :scopes, {:array, :string}
    field :setup_code_id, :binary_id
    field :status, :string
    field :user_id, :binary_id
    field :expires_at, :utc_datetime_usec
    field :decided_at, :utc_datetime_usec
    field :consumed_at, :utc_datetime_usec
    timestamps()
  end

  def statuses, do: ~w(pending approved denied)
end
