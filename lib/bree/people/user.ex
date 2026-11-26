defmodule Bree.People.User do
  @moduledoc "A person, global to the install (ADR 0011). Acts only through memberships."
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "users" do
    field :name, :string
    has_many :emails, Bree.People.UserEmail
    has_many :identities, Bree.People.Identity
    timestamps()
  end

  def changeset(user, attrs) do
    user
    |> cast(attrs, [:name])
    |> validate_required([:name])
    |> validate_length(:name, max: 200)
  end
end
