defmodule Bree.Git do
  @moduledoc """
  Organizations' git: people's linked provider accounts, connections and
  repositories (ADR 0017). Provider specifics are behind `Bree.GitProvider`;
  which provider a repository is at comes from the repository, never a default.
  """
  import Ecto.Query
  require Logger
  alias Bree.{Audit, Builder, GitProvider, People, Repo, Scope}
  alias Bree.Git.{Connection, Repository, UserTokens}

  ## Linking a person's account

  @doc "Links the person's provider account to their user and keeps the tokens that act as them."
  @spec link(Ecto.UUID.t(), module, People.identity_info(), UserTokens.tokens()) ::
          {:ok, People.Identity.t()} | {:error, :linked_to_someone_else | :other_account_linked}
  def link(user_id, provider, info, tokens) do
    with {:ok, identity} <- People.link_identity(user_id, info) do
      :ok = UserTokens.put(user_id, provider, tokens)

      Repo.system(fn ->
        Audit.record!(nil, "identity.linked",
          user_id: user_id,
          subject: identity,
          data: %{provider: provider.id(), login: identity.login}
        )
      end)

      {:ok, identity}
    end
  end

  ## Connections

  @doc """
  Connects a provider account the person can reach to the organization:
  `external_id` names it (on GitHub, the installation id), or nil picks the
  only one. Owners only, with a linked provider account: the provider, not
  Bree, says which accounts they may connect.
  """
  def connect(%Scope{org: org, principal: principal}, provider_id, external_id) do
    with :ok <- owner(principal),
         {:ok, provider} <- provider(provider_id),
         {:ok, token} <- user_token(principal, provider),
         {:ok, accounts} <- provider.connectable(token),
         {:ok, account} <- pick(accounts, external_id) do
      now = DateTime.utc_now()

      row = %{
        id: UUIDv7.generate(),
        org_id: org.id,
        provider: provider.id(),
        host: provider.host(),
        external_id: account.external_id,
        account: account.account,
        created_by_id: principal.id,
        inserted_at: now,
        updated_at: now
      }

      Repo.with_org(org.id, fn ->
        case Repo.insert_all(Connection, [row], on_conflict: :nothing, returning: true) do
          {1, [connection]} ->
            Audit.record!(org.id, "git.connected",
              principal_id: principal.id,
              subject: connection,
              data: %{provider: row.provider, account: row.account, external_id: row.external_id}
            )

            {:ok, connection}

          {0, _} ->
            {:error, :already_connected}
        end
      end)
    end
  end

  defp pick([], _), do: {:error, :none_connectable}
  defp pick([one], nil), do: {:ok, one}
  defp pick(accounts, nil), do: {:error, {:choose, accounts}}

  defp pick(accounts, id),
    do:
      Enum.find(accounts, &(&1.external_id == to_string(id)))
      |> then(&if(&1, do: {:ok, &1}, else: {:error, :not_connectable}))

  def connections(%Scope{org: org}),
    do:
      Repo.with_org(org.id, fn ->
        Repo.all(from c in Connection, where: c.org_id == ^org.id, order_by: c.inserted_at)
      end)

  ## Repositories

  @doc """
  Adds a repository the organization's connections can reach. `path` is
  `owner/name`, optionally after the host (`github.com/owner/name`).
  """
  def add_repository(%Scope{org: org, principal: principal} = scope, path) do
    with :ok <- owner(principal),
         {:ok, host, path} <- split_path(path),
         {:ok, connection, provider} <- connection_for(scope, host, path),
         {:ok, found} <- provider.repository(connection, path) do
      now = DateTime.utc_now()

      Repo.with_org(org.id, fn ->
        {1, [repo]} =
          Repo.insert_all(
            Repository,
            [
              %{
                id: UUIDv7.generate(),
                org_id: org.id,
                connection_id: connection.id,
                provider: provider.id(),
                host: connection.host,
                external_id: found.external_id,
                path: found.path,
                default_branch: found.default_branch,
                inserted_at: now,
                updated_at: now
              }
            ],
            on_conflict: {:replace, [:connection_id, :path, :default_branch, :updated_at]},
            conflict_target: [:org_id, :provider, :host, :external_id],
            returning: true
          )

        Audit.record!(org.id, "git.repository_added",
          principal_id: principal.id,
          subject: repo,
          data: %{provider: repo.provider, path: repo.path}
        )

        {:ok, repo}
      end)
    end
  end

  def repositories(%Scope{org: org}),
    do:
      Repo.with_org(org.id, fn ->
        Repo.all(from r in Repository, where: r.org_id == ^org.id, order_by: r.path)
      end)

  @doc "The organization's repository at `path` (`owner/name` or `host/owner/name`)."
  @spec get_repository(Ecto.UUID.t(), String.t()) ::
          {:ok, Repository.t()} | {:error, :not_found | :ambiguous}
  def get_repository(org_id, path) do
    with {:ok, host, path} <- split_path(path) do
      query = from r in Repository, where: r.org_id == ^org_id and r.path == ^path
      query = if host, do: where(query, [r], r.host == ^host), else: query

      case Repo.with_org(org_id, fn -> Repo.all(query) end) do
        [repo] -> {:ok, repo}
        [] -> {:error, :not_found}
        _ -> {:error, :ambiguous}
      end
    end
  end

  @doc "Fetches `ref` of the repository (its default branch when nil) into the organization's source store."
  def fetch(%Repository{} = repo, ref) do
    with {:ok, provider} <- provider(repo.provider),
         %Connection{} = connection <-
           Repo.with_org(repo.org_id, fn -> Repo.get(Connection, repo.connection_id) end) ||
             {:error, :not_connected},
         {:ok, credential} <- provider.fetch_credential(connection, repo) do
      Logger.info("fetching #{repo.path}@#{ref || repo.default_branch}", org_id: repo.org_id)

      Builder.fetch_git(
        repo.org_id,
        provider.clone_url(repo),
        ref || repo.default_branch,
        credential
      )
    end
  end

  defp connection_for(%Scope{} = scope, host, path) do
    [owner | _] = String.split(path, "/")

    matches =
      for c <- connections(scope),
          host == nil or c.host == host,
          String.downcase(c.account) == String.downcase(owner),
          do: c

    case matches do
      [c] -> with {:ok, p} <- provider(c.provider), do: {:ok, c, p}
      [] -> {:error, :no_connection}
      _ -> {:error, :ambiguous}
    end
  end

  defp split_path(path) when is_binary(path) do
    case String.split(path, "/") do
      [owner, name] when owner != "" and name != "" ->
        {:ok, nil, path}

      [host, owner, name] when host != "" and owner != "" and name != "" ->
        {:ok, host, owner <> "/" <> name}

      _ ->
        {:error, :invalid_path}
    end
  end

  defp split_path(_), do: {:error, :invalid_path}

  defp owner(%{role: "owner"}), do: :ok
  defp owner(_), do: {:error, :not_an_owner}

  defp provider(id) do
    case GitProvider.get(id) do
      nil -> {:error, :unknown_provider}
      p -> {:ok, p}
    end
  end

  defp user_token(%{user_id: user_id}, provider) when is_binary(user_id) do
    case UserTokens.access(user_id, provider) do
      {:ok, token} -> {:ok, token}
      {:error, :not_linked} -> {:error, {:not_linked, provider.id()}}
      error -> error
    end
  end

  defp user_token(_, provider), do: {:error, {:not_linked, provider.id()}}
end
