defmodule Bree.Agents.Provisioner do
  @moduledoc """
  What an agent's sandbox is: its template, its egress policy and its harness
  session. Model access comes from the organization (ADR 0012). Config
  (`:bree, Bree.Agents.Provisioner`):

    * `tool_gateway_url` — the core's MCP endpoint as sandboxes reach it
    * `tool_gateway_audience` — the audience of the actor JWT the gateway injects
    * `git_gateway_url` — the git gateway as sandboxes reach it (ADR 0017)
  """

  alias Bree.Agents.{Agent, Instructions}
  alias Bree.Git.Repository
  alias Bree.{Profiles, Repo}

  @doc """
  The agent's egress rules and runner session, or why it can't run. Options
  go to `rules/3`.
  """
  def plan(%Agent{} = agent, opts \\ []) do
    repo = repository(agent)

    with {:ok, kind, rules} <- rules(agent, repo, opts) do
      {:ok, rules, session(agent, kind, repo)}
    end
  end

  @doc """
  The agent's egress rules, composed by `Bree.Network.compose/4`: the model
  API, the tool gateway, the git gateway for agents in a repository, the hosts
  of secrets granted to agents (ADR 0025), then its network rules (ADR 0033).
  """
  def rules(%Agent{} = agent, repo, opts \\ []) do
    with {:ok, kind, composed} <- policy(agent, repo, opts), do: {:ok, kind, composed.rules}
  end

  @doc "The agent's composed policy with each rule's source, as `rules/3` writes it."
  def policy(%Agent{} = agent, repo, opts \\ []) do
    with {:ok, kind, model_rule} <- Bree.Models.access(agent.org_id, agent.harness),
         {:ok, composed} <-
           Bree.Network.compose(agent, repo, fixed(agent, repo, model_rule), opts) do
      {:ok, kind, composed}
    end
  end

  defp fixed(agent, repo, model_rule) do
    [
      {%{type: "bree", name: "model API"}, model_rule},
      {%{type: "bree", name: "tool gateway"}, tool_gateway_rule()}
    ] ++
      if(repo, do: [{%{type: "bree", name: "git gateway"}, git_gateway_rule()}], else: []) ++
      secret_rules(agent, repo)
  end

  defp secret_rules(%Agent{app_id: app_id}, _repo) when app_id != nil, do: []

  defp secret_rules(agent, repo) do
    path = repo && repo.path

    for s <- Bree.Secrets.own_for_org(agent.org_id),
        Bree.Secrets.Grant.allows_agent?(s.grant, path) do
      egress = s.grant["egress"]

      header =
        %{
          header: egress["header"],
          credential_uri: Bree.Models.credential_uri(agent.org_id, s.name)
        }
        |> then(&if(egress["prefix"], do: Map.put(&1, :prefix, egress["prefix"]), else: &1))

      {%{type: "secret", name: s.name},
       %{https: %{hostnames: egress["hosts"], effects: %{replace_headers: [header]}}}}
    end
  end

  @doc "The repository a task agent's task works in."
  def repository(%Agent{kind: "task"} = agent) do
    task = Repo.get_by!(Bree.Tasks.Task, agent_id: agent.id)
    Repo.get!(Repository, task.repository_id)
  end

  def repository(%Agent{kind: "run"} = agent) do
    case Bree.Extensions.AgentRuns.checkout_for(agent) do
      {repo, _} -> repo
      nil -> nil
    end
  end

  def repository(_agent), do: nil

  @doc "What the agent's workspace is cloned from: `{repository, %{ref, commit}, key}`, or nil."
  def checkout(%Agent{kind: "task"} = agent) do
    task = Repo.get_by!(Bree.Tasks.Task, agent_id: agent.id)
    {Repo.get!(Repository, task.repository_id), task, task.id}
  end

  def checkout(%Agent{kind: "run"} = agent) do
    case Bree.Extensions.AgentRuns.checkout_for(agent) do
      {repo, source} -> {repo, source, agent.id}
      nil -> nil
    end
  end

  def checkout(_agent), do: nil

  defp task(%Agent{kind: "task"} = agent), do: Repo.get_by!(Bree.Tasks.Task, agent_id: agent.id)
  defp task(_agent), do: nil

  @doc """
  The script that checks out a task's repository into its workspace, once:
  `/workspace` becomes a clone whose origin is the git gateway. The gateway's
  placeholder header is replaced by the egress gateway with the sandbox's JWT.
  """
  # The snapshot may hold an older commit's files: the checkout replaces them, and files that commit has since deleted go.
  def checkout_script(%Repository{} = repo, %{ref: ref, commit: commit}) do
    gateway = String.trim_trailing(config()[:git_gateway_url], "/") <> "/"
    origin = gateway <> repo.host <> "/" <> repo.path <> ".git"
    branch = String.replace_prefix(ref, "refs/heads/", "")

    """
    set -e
    cd /workspace
    if git rev-parse -q --verify HEAD >/dev/null 2>&1; then exit 0; fi
    git init -q
    git config #{sh("http.#{gateway}.extraHeader")} "Authorization: Bearer placeholder"
    git remote remove origin 2>/dev/null || true
    git remote add origin #{sh(origin)}
    git fetch -q --depth=50 origin #{sh(ref)}
    git checkout -q -f -B #{sh(branch)} #{sh(commit)}
    git clean -q -f -d
    git branch -q --set-upstream-to=origin/#{sh(branch)} 2>/dev/null || true
    """
  end

  defp sh(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"

  defp git_gateway_rule do
    uri = URI.parse(config()[:git_gateway_url])

    %{
      http: %{
        hostnames: [uri.host],
        ports: [uri.port],
        effects: %{
          replace_headers: [
            %{
              header: "Authorization",
              prefix: "Bearer ",
              actor_jwt: %{audiences: [config()[:tool_gateway_audience]], expiration_seconds: 900}
            }
          ]
        }
      }
    }
  end

  @doc "The egress rule that lets a sandbox reach the core, with its actor JWT as `Authorization`."
  def core_rule, do: tool_gateway_rule()

  @doc "The core's base URL as sandboxes reach it."
  def core_url do
    uri = URI.parse(config()[:tool_gateway_url])
    "#{uri.scheme}://#{uri.host}:#{uri.port}"
  end

  defp tool_gateway_rule do
    uri = URI.parse(config()[:tool_gateway_url])

    %{
      http: %{
        hostnames: [uri.host],
        ports: [uri.port],
        effects: %{
          replace_headers: [
            %{
              header: "Authorization",
              prefix: "Bearer ",
              actor_jwt: %{audiences: [config()[:tool_gateway_audience]], expiration_seconds: 900}
            }
          ]
        }
      }
    }
  end

  defp session(%Agent{} = agent, model_credential, repo) do
    %{
      model_credential: model_credential,
      harness: agent.harness,
      model: agent.model,
      cwd: "/workspace",
      system_prompt: Instructions.system_prompt(agent, repo, task(agent)),
      builtin_tools: agent.kind != "front",
      mcp_servers: mcp_servers(agent),
      mcp_tool_timeout_s: Bree.Tools.Approvals.longest_call_s()
    }
    |> Map.merge(prompt_mode(agent))
  end

  defp prompt_mode(agent) do
    if Profiles.delegates?(Profiles.of(agent)),
      do: %{},
      else: %{system_prompt_mode: "override"}
  end

  # The placeholder header is replaced by the egress gateway with the sandbox's JWT.
  defp mcp_servers(%Agent{}) do
    [
      %{
        type: "http",
        name: "bree",
        url: config()[:tool_gateway_url],
        headers: [%{name: "Authorization", value: "Bearer placeholder"}]
      }
    ]
  end

  defp config, do: Application.fetch_env!(:bree, __MODULE__)
end
