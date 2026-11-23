defmodule Bree.Accounts.Organization do
  @moduledoc false
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "organizations" do
    field :name, :string
    field :slug, :string
    field :atespace, :string
    timestamps()
  end

  def changeset(org, attrs) do
    org
    |> cast(attrs, [:name, :slug, :atespace])
    |> validate_required([:name, :slug, :atespace])
    |> validate_format(:slug, ~r/^[a-z0-9][a-z0-9-]{0,62}$/)
    |> validate_format(:atespace, ~r/^[a-z0-9][a-z0-9-]{0,62}$/)
    |> unique_constraint(:slug)
    |> unique_constraint(:atespace)
  end
end
