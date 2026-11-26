defmodule Bree.Agents.Provisioner do
  @moduledoc """
  What an agent's sandbox is: its template, its egress policy and its harness
  session. Model access comes from the organization (ADR 0012). Config
  (`:bree, Bree.Agents.Provisioner`):

    * `template` — the actor template, or `{:file, path}` to read its name from a file
    * `tool_gateway_url` — the core's MCP endpoint as sandboxes reach it
    * `tool_gateway_audience` — the audience of the actor JWT the gateway injects
  """

  alias Bree.Agents.{Agent, Instructions}

  def template do
    case config()[:template] do
      {:file, path} -> path |> File.read!() |> String.trim()
      name when is_binary(name) -> name
    end
  end

  @doc """
  The agent's egress rules and runner session, or why it can't run: the model
  API with the organization's credential for every agent, plus the tool gateway
  for front agents.
  """
  def plan(%Agent{} = agent) do
    with {:ok, kind, model_rule} <- Bree.Models.access(agent.org_id, agent.harness) do
      rules = if agent.kind == "front", do: [model_rule, tool_gateway_rule()], else: [model_rule]
      {:ok, rules, session(agent, kind)}
    end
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

  defp session(%Agent{} = agent, model_credential) do
    %{
      model_credential: model_credential,
      harness: agent.harness,
      model: agent.model,
      cwd: "/workspace",
      system_prompt: Instructions.system_prompt(agent),
      builtin_tools: agent.kind != "front",
      mcp_servers: mcp_servers(agent)
    }
  end

  # The placeholder header is replaced by the egress gateway with the actor's JWT.
  defp mcp_servers(%Agent{kind: "front"}) do
    [
      %{
        type: "http",
        name: "bree",
        url: config()[:tool_gateway_url],
        headers: [%{name: "Authorization", value: "Bearer placeholder"}]
      }
    ]
  end

  defp mcp_servers(_agent), do: []

  defp config, do: Application.fetch_env!(:bree, __MODULE__)
end
