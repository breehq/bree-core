defmodule Bree.InstanceSecrets.Secret do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:name, :string, autogenerate: false}
  schema "instance_secrets" do
    field :keyring, :string
    field :ciphertext, :binary, redact: true
    field :set_by_id, :binary_id
    timestamps(type: :utc_datetime_usec)
  end
end
