defmodule Bree.Agents.Provisioner do
  @moduledoc """
  What an agent's sandbox is: its template, its egress policy and its harness
  session. Config (`:bree, Bree.Agents.Provisioner`):

    * `template` — the actor template, or `{:file, path}` to read its name from a file
    * `model_egress` — egress rules for the model API, with credentials injected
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

  @doc "Egress rules: the model API for every agent, plus the tool gateway for front agents."
  def egress_rules(%Agent{kind: kind}) do
    model = config()[:model_egress] || []
    if kind == "front", do: model ++ [tool_gateway_rule()], else: model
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

  @doc "The body of the runner's `PUT /v0/session`."
  def session(%Agent{} = agent) do
    %{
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
