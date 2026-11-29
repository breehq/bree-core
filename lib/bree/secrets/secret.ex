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
    # Counts the values it has had; a build step's key covers it (ADR 0025).
    field :version, :integer, default: 1
    field :grant, :map
    timestamps()
  end
end
