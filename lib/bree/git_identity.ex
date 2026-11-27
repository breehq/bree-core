defmodule Bree.GitIdentity do
  @moduledoc """
  Who a turn's commits are by (ADR 0017): the acting principal's GitHub
  identity, with GitHub's noreply address so commits link to their account
  without exposing an email. A principal without one gets none, and the
  workspace refuses to commit rather than guess.

  This is attribution, not authority: the git gateway authenticates every push
  as the turn's principal.
  """
  alias Bree.Accounts.Principal
  alias Bree.People
  alias Bree.People.{Identity, User}

  @spec for_principal(Principal.t()) :: %{name: String.t(), email: String.t()} | nil
  def for_principal(%Principal{user_id: user_id}) when is_binary(user_id) do
    with %User{} = user <- People.get_user(user_id),
         %Identity{subject: id, login: login} when is_binary(login) <-
           Enum.find(People.identities(user), &(&1.provider == "github")) do
      %{name: user.name || login, email: "#{id}+#{login}@users.noreply.github.com"}
    else
      _ -> nil
    end
  end

  # Bree's own identity is the GitHub App's bot, which comes with the app.
  def for_principal(%Principal{}), do: nil
end
