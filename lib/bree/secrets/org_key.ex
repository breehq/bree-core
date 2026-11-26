defmodule Bree.Secrets.OrgKey do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:org_id, :binary_id, autogenerate: false}
  schema "org_keys" do
    field :keyring, :string
    field :wrapped_key, :binary, redact: true
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
