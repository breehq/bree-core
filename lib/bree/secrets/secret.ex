defmodule Bree.Secrets.Secret do
  @moduledoc "An organization's secret: its value sealed with the organization's data key."
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "secrets" do
    field :org_id, :binary_id
    field :name, :string
    field :kind, :string
    field :ciphertext, :binary, redact: true
    field :set_by_id, :binary_id
    timestamps()
  end
end
