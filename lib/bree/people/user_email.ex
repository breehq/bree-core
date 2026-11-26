defmodule Bree.People.UserEmail do
  @moduledoc "A verified email address of a user. Invitations match on these."
  use Bree.Schema

  schema "user_emails" do
    belongs_to :user, Bree.People.User
    field :email, :string
    field :verified_at, :utc_datetime_usec
    timestamps()
  end
end
