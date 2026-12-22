defmodule Bree.Tools.Help do
  @moduledoc "Answers an agent's question about what Bree can do, from the catalog (ADR 0013)."
  @behaviour Bree.Tools.Tool

  require Logger
  alias Bree.{Catalog, Profiles, Tools}
  alias Bree.MCP.Servers

  @impl true
  def name, do: "bree_help"

  @impl true
  def description,
    do:
      "Help: what Bree can do and how. Ask in your own words (\"can I open a pull request?\", " <>
        "\"how do I watch a task?\", \"can you do this in Linear?\") or name a tool, procedure, MCP server or section. Returns the matching " <>
        "capabilities, each marked available to you now, available once something is set up (and the " <>
        "command an owner runs), for another kind of agent, or done by people with the CLI. " <>
        "Procedures come with their steps."

  @impl true
  def plain_description,
    do:
      "Help: what you can do here and how. Ask in your own words, or name a tool, procedure, " <>
        "MCP server or section. Procedures come with their steps."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "question" => %{
          "type" => "string",
          "description" =>
            "What you want to do or know, or an exact tool, procedure or section name"
        }
      },
      "required" => ["question"]
    }

  @impl true
  def catalog,
    do: %{
      section: :help,
      when: "Before telling anyone you can't do something, and when you're unsure how.",
      keywords: [
        "can't",
        "cannot",
        "capability",
        "possible",
        "how do",
        "unable",
        "procedure",
        "skill"
      ],
      always_load: true,
      cli: ["bree help --json <question>"],
      api: ["GET /api/v0/catalog"]
    }

  @impl true
  def agents, do: [:front, :task, :run]

  @impl true
  def call(%{agent: %{app_id: app_id}} = ctx, args) when app_id != nil do
    version = Profiles.of(ctx.agent)
    tools = Tools.list(ctx)
    usable = Bree.Tools.Policy.usable(ctx, Enum.map(tools, &Tools.spec(&1).name))

    entries =
      for tool <- tools, name = Tools.spec(tool).name, MapSet.member?(usable, name) do
        %{
          "name" => name,
          "description" => Tools.description(tool, Profiles.delegates?(version))
        }
      end

    {:ok,
     %{
       "entries" => entries ++ app_procedures(version, args["question"]),
       "note" =>
         "These are the tools you can use right now in this app's conversation. " <>
           "Anything else isn't possible now: say so plainly."
     }}
  end

  def call(ctx, %{"question" => question}) do
    entries = entries(ctx, Profiles.of(ctx.agent))
    found = Catalog.search(question, entries)

    Logger.info("bree_help matched #{length(found)}: #{Enum.map_join(found, ", ", & &1.id)}",
      org_id: ctx.org.id,
      agent_id: ctx.agent.id,
      agent_kind: ctx.agent.kind
    )

    case found do
      [] ->
        {:ok,
         %{
           "entries" => [],
           "note" =>
             "Nothing matched. Ask again in other words, or name a section or an entry from this index. " <>
               "If it isn't here, Bree can't do it yet: say so plainly.",
           "index" => Catalog.index(entries)
         }}

      found ->
        {:ok, %{"entries" => Enum.map(found, &Catalog.for_agent(&1, ctx))}}
    end
  end

  defp entries(ctx, version) do
    if Profiles.delegates?(version),
      do: Catalog.entries_for(ctx.org) ++ Profiles.procedure_entries(version),
      else: plain_entries(ctx) ++ Profiles.procedure_entries(version)
  end

  defp plain_entries(ctx) do
    tools =
      for tool <- Tools.list(ctx), is_atom(tool) do
        %{Catalog.tool_entry(tool) | what: Tools.description(tool, false), when: nil}
      end

    servers =
      for s <- Servers.list(ctx.org.id), s.auth != "app", ctx.agent.kind in s.kinds do
        %{Catalog.server_entry(s) | when: nil}
      end

    tools ++ servers
  end

  defp app_procedures(version, question) do
    asked = question |> to_string() |> String.downcase()

    for e <- Profiles.procedure_entries(version) do
      listed = %{"name" => e.id, "description" => e.what}

      if String.contains?(asked, String.downcase(e.id)),
        do: Map.put(listed, "steps", e.steps),
        else: listed
    end
  end
end
