defmodule Bree.GitProvider do
  @moduledoc """
  What differs between git providers (ADR 0017). GitHub is the first; each
  provider is a module implementing this behaviour, and nothing outside these
  modules knows a provider's conventions. Callbacks are added as features need
  them: connecting, minting tokens and API actions come next.
  """

  @type identity :: %{subject: String.t(), login: String.t()}

  @doc "The provider's id, as stored with identities and repositories."
  @callback id() :: String.t()

  @doc "The address commits use to link to the person's account without exposing their email."
  @callback commit_email(identity) :: String.t()

  @type delivery :: %{id: String.t(), event: String.t()}

  @doc """
  Checks that a webhook delivery came from the provider: its signature over the
  raw body, with the install's webhook secret. Anything unverifiable is refused.
  """
  @callback verify_webhook(headers :: [{String.t(), String.t()}], body :: binary) ::
              {:ok, delivery}
              | {:error, :not_configured | :unsigned | :bad_signature | :malformed}

  @doc "The connection a verified delivery came through, as the provider's id for it, or `:none`."
  @callback delivered_through(payload :: map) :: {:ok, String.t()} | :none

  @doc "The branch a verified push delivery moved, or `:ignore` for anything else."
  @callback pushed_branch(event :: String.t(), payload :: map) ::
              {:ok, %{repository: String.t(), branch: String.t()}} | :ignore

  @doc """
  The pull request a verified delivery closed, merged or reopened, or
  `:ignore` for anything else. Bree reads its state afresh (ADR 0032).
  """
  @callback pull_request_changed(event :: String.t(), payload :: map) ::
              {:ok, %{repository: String.t(), number: pos_integer}} | :ignore

  @doc """
  What a verified delivery says about Bree's access (ADR 0036): the
  connection's new status, the repositories taken out of it, or `:ignore`.
  """
  @callback access_changed(event :: String.t(), payload :: map) ::
              {:connection, String.t()} | {:repositories_removed, [String.t()]} | :ignore

  @type tokens :: Bree.Git.UserTokens.tokens()
  @type account :: %{external_id: String.t(), account: String.t()}
  @type repository :: %{external_id: String.t(), path: String.t(), default_branch: String.t()}
  @type credential :: %{username: String.t(), token: String.t()}

  @doc "The provider's host, such as github.com."
  @callback host() :: String.t()

  @doc "Where a person authorizes Bree to act as them, returning to `redirect_uri`."
  @callback link_url(state :: String.t(), redirect_uri :: String.t()) ::
              {:ok, String.t()} | {:error, :not_configured}

  @doc "Finishes linking: who the person is at the provider, and the tokens that act as them."
  @callback link(params :: map, redirect_uri :: String.t()) ::
              {:ok, Bree.People.identity_info(), tokens} | {:error, String.t()}

  @callback refresh_user_token(refresh :: String.t()) ::
              {:ok, tokens} | {:error, :expired | String.t()}

  @doc "The accounts or groups the person can connect: those where Bree's app is installed and they have access."
  @callback connectable(user_token :: String.t()) :: {:ok, [account]} | {:error, String.t()}

  @doc "A repository in a connection's account, as the connection sees it."
  @callback repository(Bree.Git.Connection.t(), path :: String.t()) ::
              {:ok, repository} | {:error, :not_found | String.t()}

  @doc "A read-only credential for one fetch of one repository."
  @callback fetch_credential(Bree.Git.Connection.t(), Bree.Git.Repository.t()) ::
              {:ok, credential} | {:error, String.t()}

  @typedoc "Who a push or an API action acts as: a person, by their linked token, or Bree's own app."
  @type acting :: {:user, String.t()} | :app

  @doc "A credential for pushes to one repository, acting as `acting`."
  @callback push_credential(Bree.Git.Connection.t(), Bree.Git.Repository.t(), acting) ::
              {:ok, credential} | {:error, String.t()}

  @doc "Opens a pull request (GitLab: a merge request) from `head` into `base`."
  @callback open_pull_request(Bree.Git.Connection.t(), Bree.Git.Repository.t(), acting, %{
              title: String.t(),
              body: String.t(),
              head: String.t(),
              base: String.t()
            }) :: {:ok, %{number: integer, url: String.t()}} | {:error, String.t()}

  @doc "Whether `acting` can read the repository. Bree's own app always can."
  @callback readable?(Bree.Git.Connection.t(), Bree.Git.Repository.t(), acting) ::
              boolean | {:error, String.t()}

  @type pull_request :: %{
          number: pos_integer,
          url: String.t(),
          head: String.t(),
          same_repository: boolean,
          state: String.t()
        }

  @doc "A pull request (GitLab: merge request) of the repository, as `acting` sees it."
  @callback pull_request(Bree.Git.Connection.t(), Bree.Git.Repository.t(), acting, pos_integer) ::
              {:ok, pull_request} | {:error, :not_found | String.t()}

  @doc "Refs whose tip is `commit`: the heads of pull requests (merge requests), then branches."
  @callback refs_at(Bree.Git.Connection.t(), Bree.Git.Repository.t(), commit :: String.t()) ::
              {:ok, [String.t()]} | {:error, String.t()}

  @doc "The repository's URL for git's smart HTTP protocol."
  @callback clone_url(Bree.Git.Repository.t()) :: String.t()

  @doc "The provider module for an id, or nil for one this install doesn't know."
  @spec get(String.t()) :: module | nil
  def get(id), do: Map.get(providers(), id)

  defp providers do
    for p <- Application.get_env(:bree, __MODULE__, [])[:providers] || [Bree.GitProviders.GitHub],
        into: %{},
        do: {p.id(), p}
  end
end
