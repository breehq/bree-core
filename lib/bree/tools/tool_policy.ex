defmodule Bree.Tools.ToolPolicy do
  @moduledoc "Shows the calling agent the organization's tool policy and MCP servers (ADR 0018)."
  @behaviour Bree.Tools.Tool

  alias Bree.MCP.Servers
  alias Bree.Tools.Policy

  @impl true
  def name, do: "tool_policy"

  @impl true
  def description,
    do:
      "Tool policy: the organization's MCP servers and which tools you may call here, which wait for a person's approval " <>
        "(and who decides), and why. Read-only; owners change it with bree tools policy and bree mcp."

  @impl true
  def plain_description,
    do:
      "Tool policy: the organization's MCP servers and which tools you may call here, which wait for a person's approval " <>
        "(and who decides), and why. Read-only; owners change it."

  @impl true
  def input_schema, do: %{"type" => "object", "properties" => %{}}

  @impl true
  def catalog,
    do: %{
      section: :tools,
      when:
        "When a tool is missing or refused, when a call waits for approval, or before saying you can't use a service.",
      keywords: [
        "mcp",
        "mcp server",
        "tool policy",
        "denied",
        "not allowed",
        "approval",
        "ask",
        "linear",
        "sentry",
        "integration"
      ],
      cli: ["bree tools policy show", "bree mcp list", "bree approvals list"],
      api: ["GET /api/v0/tool-policy"]
    }

  @impl true
  def agents, do: [:front, :task, :run]

  @impl true
  def call(ctx, _args) do
    policy = Policy.load(ctx.org.id)
    facts = Policy.facts(ctx)

    tools =
      for tool <- Bree.Tools.offered(ctx) do
        name = Bree.Tools.spec(tool).name
        d = Policy.decide(policy, name, facts)
        %{tool: name, outcome: d.outcome, why: d.why, approvers: d.approvers}
      end

    {:ok,
     %{
       you: facts,
       settings: %{mode: policy.settings.mode, allowed: policy.settings.allowed},
       rules: Enum.map(policy.rules, &Policy.rule_view/1),
       servers:
         for s <- Servers.list(ctx.org.id) do
           %{
             name: s.name,
             description: s.description,
             auth: s.auth,
             kinds: s.kinds,
             switch: %{mode: s.tools_mode, allowed: s.tools_allowed},
             last_error: s.last_error
           }
         end,
       tools: tools
     }}
  end
end
