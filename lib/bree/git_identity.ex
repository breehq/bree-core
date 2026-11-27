defmodule Bree.GitIdentity do
  @moduledoc """
  Who an agent's commits are by (ADR 0017): the acting principal's identity at
  the repository's git provider, with the provider's address for linking
  commits to the account. A principal without one gets none, and the
  workspace refuses to commit rather than guess. The provider comes from the
  repository, never from a default.

  This is attribution, not authority: the git gateway authenticates every push
  as the person the agent acts for.
  """
  alias Bree.Accounts.Principal
  alias Bree.People
  alias Bree.People.{Identity, User}

  @spec for_principal(Principal.t(), module) :: %{name: String.t(), email: String.t()} | nil
  def for_principal(%Principal{user_id: user_id}, provider) when is_binary(user_id) do
    with %User{} = user <- People.get_user(user_id),
         %Identity{login: login} = identity when is_binary(login) <-
           Enum.find(People.identities(user), &(&1.provider == provider.id())) do
      %{name: user.name || login, email: provider.commit_email(identity)}
    else
      _ -> nil
    end
  end

  # Bree's own identity comes from the provider's connection (the GitHub App's bot).
  def for_principal(%Principal{}, _provider), do: nil
end
