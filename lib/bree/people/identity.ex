defmodule Bree.People.Identity do
  @moduledoc "A sign-in identity: a provider's id for a user, such as their GitHub account."
  use Bree.Schema

  @type t :: %__MODULE__{}

  schema "user_identities" do
    belongs_to :user, Bree.People.User
    field :provider, :string
    field :subject, :string
    field :login, :string
    timestamps()
  end
end
