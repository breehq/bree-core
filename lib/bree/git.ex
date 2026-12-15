defmodule Bree.Git do
  @moduledoc """
  Organizations' git: people's linked provider accounts, connections and
  repositories (ADR 0017). Provider specifics are behind `Bree.GitProvider`;
  which provider a repository is at comes from the repository, never a default.

  A connection the provider suspended or removed, and a repository taken out
  of one, stay listed with their status, and nothing starts on them
  (ADR 0036): `check_active/1` says why, and what fixes it.
  """
  import Ecto.Query
  require Logger
  alias Bree.{Audit, Builder, GitProvider, People, Repo, Scope}
  alias Bree.Git.{Connection, Repository, UserTokens}

  ## Linking a person's account

  @commit ~r/^[0-9a-f]{40}$/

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
            # Visible only when this organization holds it; another's is hidden by row security.
            case Repo.get_by(Connection,
                   provider: row.provider,
                   host: row.host,
                   external_id: row.external_id
                 ) do
              %Connection{} = existing -> {:ok, existing, :unchanged}
              nil -> {:error, :already_connected}
            end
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
                status: "active",
                inserted_at: now,
                updated_at: now
              }
            ],
            on_conflict:
              {:replace, [:connection_id, :path, :default_branch, :status, :updated_at]},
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

  def repositories(%Scope{org: org}), do: list_repositories(org.id)

  ## Losing access (ADR 0036)

  @doc """
  Applies what a delivery through `connection` says about access, inside the
  webhook's transaction: the connection's new status, or repositories taken
  out of it. A removed connection stays removed, and its repositories too.
  """
  def access_changed(connection, change, delivery_id)

  def access_changed(%Connection{status: "removed"}, _change, _delivery_id), do: :ok

  def access_changed(%Connection{status: status}, {:connection, status}, _delivery_id), do: :ok

  def access_changed(%Connection{} = connection, {:connection, status}, delivery_id) do
    updated = connection |> Ecto.Changeset.change(status: status) |> Repo.update!()

    Audit.record!(connection.org_id, "git.connection_#{status}",
      subject: updated,
      data: %{
        provider: connection.provider,
        account: connection.account,
        external_id: connection.external_id,
        from: connection.status,
        delivery: delivery_id
      }
    )

    Logger.warning("git connection #{connection.account} is #{status} now",
      org_id: connection.org_id,
      provider: connection.provider,
      delivery: delivery_id
    )

    if status == "removed" do
      Repo.all(
        from r in Repository, where: r.connection_id == ^connection.id and r.status == "active"
      )
      |> Enum.each(&repository_removed(&1, "the app was uninstalled", delivery_id))
    end

    :ok
  end

  def access_changed(%Connection{} = connection, {:repositories_removed, ids}, delivery_id) do
    Repo.all(
      from r in Repository,
        where:
          r.connection_id == ^connection.id and r.external_id in ^ids and r.status == "active"
    )
    |> Enum.each(&repository_removed(&1, "taken out of the app's installation", delivery_id))
  end

  def access_changed(_connection, :ignore, _delivery_id), do: :ok

  defp repository_removed(repo, why, delivery_id) do
    repo |> Ecto.Changeset.change(status: "removed") |> Repo.update!()

    Audit.record!(repo.org_id, "git.repository_removed",
      subject: repo,
      data: %{provider: repo.provider, path: repo.path, reason: why, delivery: delivery_id}
    )

    Logger.warning("git repository #{repo.path} removed: #{why}",
      org_id: repo.org_id,
      repository: repo.path,
      delivery: delivery_id
    )
  end

  @doc """
  `:ok` when Bree can work in the repository, else why not and what fixes
  it: its connection was removed or suspended, or the repository was taken
  out of it.
  """
  @spec check_active(Repository.t()) :: :ok | {:error, String.t()}
  def check_active(%Repository{} = repo) do
    connection = Repo.with_org(repo.org_id, fn -> Repo.get(Connection, repo.connection_id) end)

    cond do
      connection == nil or connection.status == "removed" ->
        account = (connection && connection.account) || "its account"

        {:error,
         "#{repo.path} can't be used: Bree's app was uninstalled from #{account} at #{repo.host}. " <>
           "An owner can install it again, then run: bree git connect #{repo.provider}, and bree git repos add #{repo.path}"}

      repo.status == "removed" ->
        {:error,
         "#{repo.path} can't be used: it was taken out of Bree's app installation at #{repo.host}. " <>
           "An owner can give the app access to it again, then run: bree git repos add #{repo.path}"}

      connection.status == "suspended" ->
        {:error,
         "#{repo.path} can't be used while Bree's app installation on #{connection.account} at #{repo.host} is suspended. " <>
           "An owner of #{connection.account} can unsuspend it in its GitHub settings."}

      true ->
        :ok
    end
  end

  def list_repositories(org_id),
    do:
      Repo.with_org(org_id, fn ->
        Repo.all(from r in Repository, where: r.org_id == ^org_id, order_by: r.path)
      end)

  @pattern ~r/^[A-Za-z0-9._\/*-]{1,100}$/

  @doc """
  Sets which branches Bree may push to in the repository: patterns where `*`
  matches anything, so `*` allows every branch and `bree/*` only Bree's own.
  """
  def set_push_branches(%Scope{org: org, principal: principal}, path, patterns) do
    with :ok <- owner(principal),
         true <- valid_patterns?(patterns) || {:error, :invalid_patterns},
         {:ok, repo} <- get_repository(org.id, path) do
      Repo.with_org(org.id, fn ->
        repo = repo |> Ecto.Changeset.change(push_branches: patterns) |> Repo.update!()

        Audit.record!(org.id, "git.push_branches_set",
          principal_id: principal.id,
          subject: repo,
          data: %{path: repo.path, push_branches: patterns}
        )

        {:ok, repo}
      end)
    end
  end

  defp valid_patterns?([_ | _] = patterns) when length(patterns) <= 50,
    do: Enum.all?(patterns, &(is_binary(&1) and &1 =~ @pattern))

  defp valid_patterns?(_), do: false

  @doc "Whether the repository's push rule allows the branch `ref` (`refs/heads/...`)."
  def push_allowed?(%Repository{push_branches: patterns}, "refs/heads/" <> branch) do
    Enum.any?(patterns, fn pattern ->
      regex = "^" <> (pattern |> Regex.escape() |> String.replace("\\*", ".*")) <> "$"
      Regex.match?(Regex.compile!(regex), branch)
    end)
  end

  def push_allowed?(_repo, _ref), do: false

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

  @doc "Fetches `ref` of the repository (a branch, tag or commit; its default branch when nil) into the organization's source store."
  def fetch(%Repository{} = repo, ref) when is_binary(ref) do
    if ref =~ @commit, do: fetch_commit(repo, ref), else: fetch_ref(repo, ref)
  end

  def fetch(%Repository{} = repo, nil), do: fetch_ref(repo, nil)

  # Fetches go by ref, so a commit is fetched through a ref whose tip it is,
  # and the fetched commit is checked: the ref may have moved since.
  defp fetch_commit(repo, commit) do
    with {:ok, connection, provider} <- connection_of(repo),
         {:ok, refs} <- provider.refs_at(connection, repo, commit) do
      none =
        {:error,
         "no branch or pull request of #{repo.path} points at #{String.slice(commit, 0, 12)} any more"}

      Enum.reduce_while(refs, none, fn ref, none ->
        case fetch_ref(repo, ref) do
          {:ok, %{commit: ^commit} = fetched} -> {:halt, {:ok, fetched}}
          _ -> {:cont, none}
        end
      end)
    end
  end

  defp fetch_ref(%Repository{} = repo, ref) do
    with :ok <- check_active(repo),
         {:ok, provider} <- provider(repo.provider),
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

  @doc """
  Who an agent's push or API action acts as: the person it acts for, by their
  linked token or Bree by its app. Never anyone else.
  """
  @spec acting_as(Bree.Accounts.Principal.t() | nil, module) ::
          {:ok, GitProvider.acting()} | {:error, String.t()}
  def acting_as(nil, _provider),
    do: {:error, "no one has sent the agent work, so there is no one to act for"}

  def acting_as(%{kind: kind}, _provider) when kind in ["bree", "extension"], do: {:ok, :app}

  def acting_as(%{user_id: user_id} = principal, provider) when is_binary(user_id) do
    case UserTokens.access(user_id, provider) do
      {:ok, token} ->
        {:ok, {:user, token}}

      {:error, :not_linked} ->
        {:error,
         "#{principal.name} hasn't linked a #{provider.id()} account; they can run: bree auth link #{provider.id()}"}

      {:error, message} ->
        {:error, "#{principal.name}'s #{provider.id()} token doesn't work: #{message}"}
    end
  end

  def acting_as(principal, provider),
    do: {:error, "#{principal.name} can't act at #{provider.id()}"}

  @doc """
  Whether the principal may read the repository: a person by their linked
  account, Bree's own principals always. Anyone else is refused.
  """
  @spec check_readable(Repository.t(), Bree.Accounts.Principal.t()) :: :ok | {:error, String.t()}
  def check_readable(%Repository{} = repo, principal) do
    with {:ok, connection, provider} <- connection_of(repo),
         {:ok, acting} <- acting_as(principal, provider) do
      case provider.readable?(connection, repo, acting) do
        true -> :ok
        false -> {:error, "#{principal.name} can't read #{repo.path} at #{repo.host}"}
        {:error, message} -> {:error, "couldn't check access to #{repo.path}: #{message}"}
      end
    end
  end

  @doc "A pull request of the repository, as the principal sees it."
  def pull_request(%Repository{} = repo, principal, number) when is_integer(number) do
    with {:ok, connection, provider} <- connection_of(repo),
         {:ok, acting} <- acting_as(principal, provider) do
      case provider.pull_request(connection, repo, acting, number) do
        {:ok, pr} -> {:ok, pr}
        {:error, :not_found} -> {:error, "#{repo.path} has no pull request ##{number}"}
        {:error, message} -> {:error, message}
      end
    end
  end

  defp connection_of(repo) do
    Repo.with_org(repo.org_id, fn ->
      with %Connection{} = connection <-
             Repo.get(Connection, repo.connection_id) ||
               {:error, "the repository's connection is gone"},
           {:ok, provider} <- provider(repo.provider) do
        {:ok, connection, provider}
      else
        {:error, :unknown_provider} ->
          {:error, "this install doesn't know the repository's provider"}

        error ->
          error
      end
    end)
  end

  @doc "Opens a pull request in the task's repository, as `principal`."
  def open_pull_request(%Bree.Tasks.Task{repository_id: id} = task, principal, attrs)
      when is_binary(id) do
    Repo.with_org(task.org_id, fn ->
      with %Repository{} = repo <-
             Repo.get(Repository, id) || {:error, "the task's repository is gone"},
           %Connection{} = connection <-
             Repo.get(Connection, repo.connection_id) ||
               {:error, "the repository's connection is gone"},
           {:ok, provider} <- provider(repo.provider),
           {:ok, acting} <- acting_as(principal, provider),
           attrs = Map.put_new(attrs, :base, repo.default_branch),
           {:ok, pr} <- provider.open_pull_request(connection, repo, acting, attrs) do
        Audit.record!(task.org_id, "git.pull_request_opened",
          principal_id: principal.id,
          agent_id: task.agent_id,
          subject: repo,
          data: %{
            path: repo.path,
            number: pr.number,
            url: pr.url,
            head: attrs.head,
            base: attrs.base
          }
        )

        {:ok, pr}
      else
        {:error, :unknown_provider} ->
          {:error, "this install doesn't know the repository's provider"}

        {:error, message} ->
          {:error, message}
      end
    end)
  end

  def open_pull_request(_task, _principal, _attrs),
    do: {:error, "this task doesn't work in a repository"}

  defp connection_for(%Scope{} = scope, host, path) do
    [owner | _] = String.split(path, "/")

    matches =
      for c <- connections(scope),
          c.status != "removed",
          host == nil or c.host == host,
          String.downcase(c.account) == String.downcase(owner),
          do: c

    case matches do
      [%Connection{status: "suspended"}] -> {:error, :suspended}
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
