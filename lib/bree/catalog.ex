defmodule Bree.Catalog do
  @moduledoc """
  The capability catalog (ADR 0013): one short entry for everything Bree can
  do, generated from code. Platform tools give their own entries
  (`Bree.Tools.Tool.catalog/0`, with their description as what they do);
  `Bree.Catalog.Capabilities` lists what people do through the CLI and API;
  `Bree.Catalog.Procedures` holds multi-step know-how.

  It's searched by exact names and sections, then by keywords, with no
  model involved, and each entry is marked for a caller: available now,
  available once something is set up (and how), for another kind of agent,
  or something people do.
  """

  alias Bree.Agents.Agent
  alias Bree.Catalog.{Capabilities, Entry, Procedures, Requirement}
  alias Bree.Tools.{Context, Tool}

  @sections [
    help: "asking what Bree can do",
    tasks: "tasks: start, continue, follow, stop or cancel them",
    repositories: "repositories and pull requests",
    environments: "your sandbox's environment: validate, build and move into a build",
    network: "network access: what your sandbox can reach, and asking for more",
    slack: "Slack channels",
    tools:
      "MCP servers, the tool policy, and approvals: which tools you may call and who decides",
    extensions:
      "extensions: the guide, event types and samples, installed extensions and what they did",
    answers: "answering the extension that ran you",
    people: "sign-in, organizations, members, model access and secrets",
    procedures: "step-by-step procedures"
  ]

  @doc "The sections, in order, with what each covers."
  def sections, do: @sections

  @doc "Every entry: the tools in `tools` (the registry by default), then capabilities and procedures."
  @spec entries([module]) :: [Entry.t()]
  def entries(tools \\ Bree.Tools.registry()),
    do: Enum.map(tools, &tool_entry/1) ++ Capabilities.entries() ++ Procedures.entries()

  @doc "A tool module's entry."
  @spec tool_entry(module) :: Entry.t()
  def tool_entry(tool) do
    c = tool.catalog()

    %Entry{
      id: tool.name(),
      type: :tool,
      section: c.section,
      title: tool.name(),
      what: tool.description(),
      when: c.when,
      tool: tool,
      needs: Map.get(c, :needs, []),
      agents: tool.agents(),
      always_load: Map.get(c, :always_load, false),
      keywords: Map.get(c, :keywords, []),
      cli: Map.get(c, :cli, []),
      api: Map.get(c, :api, [])
    }
  end

  ## Search

  @stop ~w(a an the i we you me my our your can could would should will do does did how what
           when where which who why is are am was be been to of for in on at by with and or
           it its this that there here please bree use using get let make want need way any
           some about from into so if then than just like also me us them they he she one)

  @type match :: {Entry.t(), number}

  @doc """
  The entries that answer `question`, best first. A question that names an
  entry finds it first; one that is a section's name gets the whole section.
  """
  @spec search(String.t(), [Entry.t()]) :: [Entry.t()]
  def search(question, entries) do
    q = question |> to_string() |> String.downcase() |> String.trim()
    section = Enum.find(Keyword.keys(@sections), &(Atom.to_string(&1) == q))

    if section do
      Enum.filter(entries, &(&1.section == section))
    else
      tokens = tokens(q)

      scored =
        for e <- entries, score = score(e, q, tokens), score > 0, do: {e, score}

      case Enum.sort_by(scored, fn {e, s} -> {-s, type_rank(e.type)} end) do
        [] ->
          []

        [{_, top} | _] = ranked ->
          ranked
          |> Enum.take_while(fn {_, s} -> s * 4 >= top end)
          |> Enum.take(6)
          |> Enum.map(&elem(&1, 0))
      end
    end
  end

  defp type_rank(:tool), do: 0
  defp type_rank(:procedure), do: 1
  defp type_rank(:capability), do: 2

  defp score(e, q, tokens) do
    named = if String.contains?(q, String.downcase(e.id)), do: 20, else: 0
    section = if stem(Atom.to_string(e.section)) in tokens, do: 4, else: 0

    keywords =
      Enum.sum(
        for k <- e.keywords do
          k = String.downcase(k)

          cond do
            String.contains?(k, " ") and String.contains?(q, k) -> 5
            not String.contains?(k, " ") and stem(k) in tokens -> 3
            true -> 0
          end
        end
      )

    title = overlap(tokens, tokens(e.title)) * 2
    body = overlap(tokens, tokens("#{e.what} #{e.when}"))
    named + section + keywords + title + body
  end

  defp overlap(a, b), do: a |> MapSet.new() |> MapSet.intersection(MapSet.new(b)) |> MapSet.size()

  @doc false
  def tokens(text) do
    text
    |> String.downcase()
    |> String.split(~r/[^a-z0-9_.\/-]+/, trim: true)
    |> Enum.flat_map(fn w -> [w | String.split(w, ~r/[_.\/-]/, trim: true)] end)
    |> Enum.map(&String.trim(&1, "."))
    |> Enum.reject(&(&1 in @stop or String.length(&1) < 2))
    |> Enum.map(&stem/1)
    |> Enum.uniq()
  end

  defp stem(w) do
    cond do
      String.length(w) > 5 and String.ends_with?(w, "ing") ->
        String.slice(w, 0..-4//1)

      String.length(w) > 4 and String.ends_with?(w, "ies") ->
        String.slice(w, 0..-4//1) <> "y"

      String.length(w) > 4 and String.ends_with?(w, "ed") ->
        String.slice(w, 0..-3//1)

      String.length(w) > 3 and String.ends_with?(w, "s") and not String.ends_with?(w, "ss") ->
        String.slice(w, 0..-2//1)

      true ->
        w
    end
  end

  ## Availability

  @type status ::
          :available
          | {:needs, [Requirement.t()]}
          | :not_here
          | {:other_agent, [Tool.agent_kind()]}
          | :people

  @doc """
  Whether the caller in `ctx` can use the entry now. A tool's status agrees
  with whether it's offered (`Bree.Tools.Tool.offered?/2`).
  """
  @spec status(Entry.t(), Context.t()) :: status
  def status(%Entry{type: :capability}, _ctx), do: :people

  def status(%Entry{type: :procedure} = e, %Context{agent: agent}) do
    if agent.kind in Enum.map(e.agents, &Atom.to_string/1),
      do: :available,
      else: {:other_agent, e.agents}
  end

  def status(%Entry{type: :tool, tool: tool} = e, %Context{agent: agent} = ctx) do
    cond do
      not Tool.kind?(tool, agent.kind) ->
        {:other_agent, e.agents}

      (missing = Tool.missing(tool, ctx)) != [] ->
        {:needs, missing}

      function_exported?(tool, :available?, 1) and not tool.available?(ctx) ->
        :not_here

      true ->
        :available
    end
  end

  @doc "The entry as an agent reads it, marked for the caller in `ctx`."
  @spec for_agent(Entry.t(), Context.t()) :: map
  def for_agent(%Entry{} = e, %Context{} = ctx) do
    base = %{"id" => e.id, "type" => Atom.to_string(e.type), "what" => e.what}
    base = if e.when, do: Map.put(base, "when", e.when), else: base

    marked =
      case status(e, ctx) do
        :available ->
          Map.merge(%{"status" => "available"}, how_to_use(e))

        {:needs, missing} ->
          where = Tool.where(ctx)

          %{
            "status" => "needs_setup",
            "missing" =>
              Enum.map(missing, fn r ->
                %{
                  "need" => Requirement.describe(r),
                  "setup" => "an owner runs: " <> Requirement.setup(r, where)
                }
              end),
            "say" =>
              "Tell the person what's missing and the command above; you can use #{e.id} once it's set up."
          }

        :not_here ->
          %{"status" => "not_here", "say" => "#{e.id} isn't available where you work now."}

        {:other_agent, kinds} ->
          %{
            "status" => "other_agent",
            "agents" => Enum.map(kinds, &Atom.to_string/1),
            "how" => other_agent(ctx.agent.kind, kinds)
          }

        :people ->
          %{
            "status" => "people",
            "how" => "A person does this with the bree CLI: " <> Enum.join(e.cli, "; "),
            "needs" => Enum.map(e.needs, &Requirement.describe/1)
          }
      end

    Map.merge(base, marked)
  end

  defp how_to_use(%Entry{type: :tool, id: id}), do: %{"use" => "call #{id}"}

  defp how_to_use(%Entry{type: :procedure} = e),
    do: %{
      "use" => "follow the steps (also the skill bree:#{e.id} where skills load from Bree)",
      "steps" => e.steps,
      "files" => e.files
    }

  defp other_agent("front", kinds) do
    if :task in kinds,
      do:
        "Task agents do this. Start a task with start_task, or message an open one with message_task, and include it in the instructions.",
      else: "Not available to front agents."
  end

  defp other_agent("task", kinds) do
    if :front in kinds,
      do:
        "The conversation's front agent does this. Say so in your summary, so the person can ask there.",
      else: "Not available to task agents."
  end

  defp other_agent(_kind, _kinds),
    do: "Not available to you. Answer with what you have, and say what's missing."

  @doc "The entry for people (the API and the CLI): every kind of agent's status in the organization."
  @spec for_people(Entry.t(), Bree.Accounts.Organization.t()) :: map
  def for_people(%Entry{} = e, org) do
    status =
      for kind <- ["front", "task", "run"], into: %{} do
        ctx = %Context{agent: %Agent{kind: kind, org_id: org.id}, org: org}

        value =
          case status(e, ctx) do
            :available -> %{"status" => "available"}
            {:needs, rs} -> %{"status" => "needs_setup", "missing" => setup(rs, ctx)}
            :not_here -> %{"status" => "not_here"}
            {:other_agent, _} -> %{"status" => "not_offered"}
            :people -> %{"status" => "people"}
          end

        {kind, value}
      end

    %{
      "id" => e.id,
      "type" => Atom.to_string(e.type),
      "section" => Atom.to_string(e.section),
      "title" => e.title,
      "what" => e.what,
      "when" => e.when,
      "needs" => setup(e.needs, nil),
      "agents" => status,
      "cli" => e.cli,
      "api" => e.api,
      "steps" => e.steps
    }
  end

  defp setup(requirements, ctx) do
    where = ctx && Tool.where(ctx)

    for r <- requirements,
        do: %{"need" => Requirement.describe(r), "setup" => Requirement.setup(r, where)}
  end

  @doc "The sections and their entries' ids, for a question nothing matched."
  @spec index([Entry.t()]) :: map
  def index(entries) do
    for {section, about} <- @sections,
        ids = for(e <- entries, e.section == section, do: e.id),
        ids != [],
        into: %{},
        do: {Atom.to_string(section), %{"about" => about, "entries" => ids}}
  end
end
