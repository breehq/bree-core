defmodule Bree.Git.Gateway do
  @moduledoc """
  The core's side of the git gateway (ADR 0017). For each request a sandbox's
  git makes, the gateway asks here, and the core decides: the sandbox must be a
  task agent whose task works in that repository. A fetch reads with a token for
  that repository alone. A push acts as the person the agent acts for, at the
  branches the repository allows, and never deletes.
  """
  require Logger
  import Ecto.Query
  alias Bree.{SandboxAuth, Agents, Audit, GitIdentity, GitProvider, Repo}
  alias Bree.Accounts.Principal
  alias Bree.Agents.Lookup
  alias Bree.Git.{Connection, Repository}
  alias Bree.Tasks.Task

  @zero String.duplicate("0", 40)
  @sha ~r/^[0-9a-f]{40}$/

  @type update :: %{old: String.t(), new: String.t(), ref: String.t()}
  @type grant :: %{
          upstream: String.t(),
          username: String.t(),
          token: String.t(),
          decision_id: String.t()
        }

  @spec authorize(String.t(), String.t(), String.t(), [map] | nil) ::
          {:ok, grant} | {:error, :unauthorized | {:forbidden, String.t()}}
  def authorize(sandbox_token, repository, service, updates)
      when service in ["git-upload-pack", "git-receive-pack"] do
    with {:ok, identity} <- verify(sandbox_token),
         {:ok, agent, org} <- lookup(identity) do
      Repo.with_org(org.id, fn -> decide(agent, org, repository, service, updates) end)
    end
  end

  def authorize(_, _, _, _),
    do: {:error, {:forbidden, "only fetches and pushes go through the git gateway"}}

  defp decide(agent, org, repository, service, updates) do
    principal = Agents.acting_principal(agent.id)

    outcome =
      with {:ok, repo, connection, provider} <- task_repository(agent, repository),
           :ok <- may_push?(agent, service),
           {:ok, updates} <- parse_updates(updates),
           {:ok, credential} <-
             credential(service, updates, repo, connection, provider, principal) do
        {:ok, repo, provider, credential}
      end

    {action, repo_id} =
      case outcome do
        {:ok, repo, _, _} -> {action(service), repo.id}
        _ -> {action(service), nil}
      end

    event =
      Audit.record!(org.id, action,
        principal_id: principal && principal.id,
        agent_id: agent.id,
        outcome: if(match?({:ok, _, _, _}, outcome), do: "ok", else: "denied"),
        data: %{
          repository: repository,
          repository_id: repo_id,
          updates: Enum.map(List.wrap(updates), &Map.take(&1, ["ref", "old", "new"])),
          reason: reason(outcome)
        }
      )

    case outcome do
      {:ok, repo, provider, credential} ->
        Logger.info("#{action} #{repository} allowed", org_id: org.id, agent_id: agent.id)

        Bree.Activity.publish(org.id, "gateway.git", %{
          agent_id: agent.id,
          sandbox: agent.sandbox_name,
          action: action,
          repository: repository,
          allowed: true,
          as: principal && (principal.name || principal.handle)
        })

        {:ok,
         %{
           upstream: provider.clone_url(repo),
           username: credential.username,
           token: credential.token,
           decision_id: event.id
         }}

      {:error, {:forbidden, message}} = denied ->
        Logger.warning("#{action} #{repository} denied: #{message}",
          org_id: org.id,
          agent_id: agent.id
        )

        Bree.Activity.publish(org.id, "gateway.git", %{
          agent_id: agent.id,
          sandbox: agent.sandbox_name,
          action: action,
          repository: repository,
          allowed: false,
          reason: message
        })

        denied
    end
  end

  defp action("git-upload-pack"), do: "git.fetch"
  defp action("git-receive-pack"), do: "git.push"

  defp reason({:error, {:forbidden, message}}), do: message
  defp reason(_), do: nil

  @doc "Records how a push the gateway forwarded ended, by its decision."
  def report(decision_id, status) when is_integer(status) do
    case Ecto.UUID.cast(decision_id) do
      {:ok, id} ->
        Repo.system(fn ->
          case Repo.get(Bree.Audit.Event, id) do
            %{action: "git.push", outcome: "ok"} = decision ->
              Audit.record!(decision.org_id, "git.pushed",
                principal_id: decision.principal_id,
                agent_id: decision.agent_id,
                outcome: if(status in 200..299, do: "ok", else: "error"),
                data: %{decision_id: id, status: status, repository: decision.data["repository"]}
              )

              if status in 200..299, do: pushed_branch(decision)
              :ok

            _ ->
              {:error, :not_found}
          end
        end)

      :error ->
        {:error, :not_found}
    end
  end

  # A task works on the branch it last pushed, and its commits are its own (ADR 0030).
  defp pushed_branch(%{agent_id: agent_id, data: %{"updates" => updates}} = decision)
       when is_binary(agent_id) do
    pushed_commits(decision)

    branch =
      Enum.find_value(updates, fn
        %{"ref" => "refs/heads/" <> branch} -> branch
        _ -> nil
      end)

    if branch,
      do:
        Repo.update_all(from(t in Task, where: t.agent_id == ^agent_id),
          set: [branch: branch, updated_at: DateTime.utc_now()]
        )
  end

  defp pushed_branch(_decision), do: :ok

  defp pushed_commits(%{org_id: org_id, agent_id: agent_id, data: %{"updates" => updates}}) do
    with %Task{} = task <- Repo.get_by(Task, agent_id: agent_id),
         %Bree.Git.Repository{} = repo <-
           task.repository_id && Repo.get(Bree.Git.Repository, task.repository_id) do
      shas =
        for %{"new" => sha} <- updates, is_binary(sha), sha != String.duplicate("0", 40), do: sha

      Bree.Extensions.Actions.Origins.pushed(org_id, task.id, repo.external_id, shas)
    end

    :ok
  end

  defp verify(token) when is_binary(token) do
    case SandboxAuth.verify(token) do
      {:ok, identity} -> {:ok, identity}
      {:error, _} -> {:error, :unauthorized}
    end
  end

  defp verify(_), do: {:error, :unauthorized}

  defp lookup(%{atespace: atespace, sandbox: sandbox}) do
    case Lookup.by_sandbox(atespace, sandbox) do
      {agent, org} -> {:ok, agent, org}
      nil -> {:error, :unauthorized}
    end
  end

  defp may_push?(%{kind: "run"}, "git-receive-pack"),
    do: forbidden("a short-lived agent reads its repository; it can't push")

  defp may_push?(_agent, _service), do: :ok

  defp task_repository(%{kind: "task"} = agent, repository) do
    with %Task{repository_id: id} when is_binary(id) <- Repo.get_by(Task, agent_id: agent.id),
         %Repository{} = repo <- Repo.get(Repository, id),
         true <- same_repository?(repo, repository),
         %Connection{} = connection <- Repo.get(Connection, repo.connection_id),
         provider when provider != nil <- GitProvider.get(repo.provider) do
      {:ok, repo, connection, provider}
    else
      _ -> forbidden("this task doesn't work in #{repository}")
    end
  end

  defp task_repository(%{kind: "run"} = agent, repository) do
    with {repo, _} <- Bree.Extensions.AgentRuns.checkout_for(agent),
         true <- same_repository?(repo, repository),
         %Connection{} = connection <- Repo.get(Connection, repo.connection_id),
         provider when provider != nil <- GitProvider.get(repo.provider) do
      {:ok, repo, connection, provider}
    else
      _ -> forbidden("this agent doesn't read #{repository}")
    end
  end

  defp task_repository(_agent, repository),
    do: forbidden("this agent doesn't work in #{repository}")

  defp same_repository?(repo, path),
    do: String.downcase(repo.host <> "/" <> repo.path) == String.downcase(path)

  defp parse_updates(nil), do: {:ok, nil}

  defp parse_updates(updates) when is_list(updates) do
    if Enum.all?(updates, &valid_update?/1),
      do: {:ok, updates},
      else: forbidden("malformed ref updates")
  end

  defp parse_updates(_), do: forbidden("malformed ref updates")

  defp valid_update?(%{"old" => old, "new" => new, "ref" => "refs/" <> _ = ref}),
    do:
      old =~ @sha and new =~ @sha and String.length(ref) <= 255 and
        not String.contains?(ref, "..")

  defp valid_update?(_), do: false

  defp credential("git-upload-pack", _updates, repo, connection, provider, _principal),
    do: provider_result(provider.fetch_credential(connection, repo))

  defp credential("git-receive-pack", updates, repo, connection, provider, principal) do
    with :ok <- check_updates(updates, repo),
         {:ok, acting} <- acting_as(principal, provider) do
      provider_result(provider.push_credential(connection, repo, acting))
    end
  end

  defp check_updates(nil, _repo), do: :ok

  defp check_updates(updates, repo) do
    Enum.reduce_while(updates, :ok, fn %{"ref" => ref, "new" => new}, :ok ->
      cond do
        new == @zero ->
          {:halt, forbidden("Bree doesn't delete refs (#{ref})")}

        not String.starts_with?(ref, "refs/heads/") ->
          {:halt, forbidden("Bree pushes branches only, not #{ref}")}

        not Bree.Git.push_allowed?(repo, ref) ->
          {:halt, forbidden(branch_message(repo, ref))}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp branch_message(repo, "refs/heads/" <> branch),
    do:
      "pushes to #{branch} aren't allowed in #{repo.path}; allowed: #{Enum.join(repo.push_branches, ", ")}"

  defp acting_as(principal, provider) do
    case Bree.Git.acting_as(principal, provider) do
      {:ok, acting} -> {:ok, acting}
      {:error, message} -> forbidden(message)
    end
  end

  defp provider_result({:ok, credential}), do: {:ok, credential}
  defp provider_result({:error, message}) when is_binary(message), do: forbidden(message)
  defp provider_result({:error, other}), do: forbidden(inspect(other))

  defp forbidden(message), do: {:error, {:forbidden, message}}

  @doc "Who a task's commits are by, for `principal`, when its task works in a repository."
  def commit_identity(%Task{repository_id: id}, %Principal{} = principal) when is_binary(id) do
    with %Repository{provider: provider_id} <- Repo.get(Repository, id),
         provider when provider != nil <- GitProvider.get(provider_id) do
      GitIdentity.for_principal(principal, provider)
    else
      _ -> nil
    end
  end

  def commit_identity(_, _), do: nil
end
