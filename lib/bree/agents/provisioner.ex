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
  alias Bree.Repo

  @doc """
  The agent's egress rules and runner session, or why it can't run: the model
  API with the organization's credential and the tool gateway for every agent,
  and the git gateway for a task agent whose task works in a repository.
  """
  def plan(%Agent{} = agent) do
    with {:ok, kind, model_rule} <- Bree.Models.access(agent.org_id, agent.harness) do
      repo = repository(agent)
      rules = [model_rule, tool_gateway_rule()] ++ if(repo, do: [git_gateway_rule()], else: [])
      {:ok, rules, session(agent, kind, repo)}
    end
  end

  @doc "The repository a task agent's task works in, if any."
  def repository(%Agent{kind: "task"} = agent) do
    case Repo.get_by(Bree.Tasks.Task, agent_id: agent.id) do
      %{repository_id: id} when is_binary(id) -> Repo.get(Repository, id)
      _ -> nil
    end
  end

  def repository(_agent), do: nil

  @doc """
  The script that checks out a task's repository into its workspace, once:
  `/workspace` becomes a clone whose origin is the git gateway. The gateway's
  placeholder header is replaced by the egress gateway with the actor's JWT.
  """
  def checkout_script(%Repository{} = repo, %Bree.Tasks.Task{ref: ref, commit: commit}) do
    gateway = String.trim_trailing(config()[:git_gateway_url], "/") <> "/"
    origin = gateway <> repo.host <> "/" <> repo.path <> ".git"
    ref = ref || "refs/heads/" <> repo.default_branch
    branch = String.replace_prefix(ref, "refs/heads/", "")
    target = commit || "FETCH_HEAD"

    """
    set -e
    cd /workspace
    if git rev-parse -q --verify HEAD >/dev/null 2>&1; then exit 0; fi
    git init -q
    git config #{sh("http.#{gateway}.extraHeader")} "Authorization: Bearer placeholder"
    git remote remove origin 2>/dev/null || true
    git remote add origin #{sh(origin)}
    git fetch -q --depth=50 origin #{sh(ref)}
    git checkout -q -f -B #{sh(branch)} #{sh(target)}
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
      system_prompt: Instructions.system_prompt(agent, repo),
      builtin_tools: agent.kind != "front",
      mcp_servers: mcp_servers(agent)
    }
  end

  # The placeholder header is replaced by the egress gateway with the actor's JWT.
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
