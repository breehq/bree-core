defmodule Bree.Tools.Policy do
  @moduledoc """
  Which tool calls an organization allows (ADR 0018), for Bree's own tools,
  extensions' and those proxied from MCP servers alike. Every listing and
  every call is decided here, after the tool's own rule; a change applies to
  agents' next listing and call.

  A call is decided by the organization's rules, then its switches:

    * **Rules** name tools (an exact name, `<server>__*` or `*`) and
      conditions on the call's context: the agent's kind, its repository and
      environment, the role of the person it acts for, whether an extension
      started it, and the surface its work came from (`slack`, `api`,
      `github`, `linear`, `app:<name>`). Each says `allow`, `deny` or `ask`. Of the rules
      that apply, the most specific wins: the tool pattern first (exact, then
      `<server>__*`, then `*`), then the number of conditions. On a tie,
      `deny` beats `ask` beats `allow`.
    * **Switches** decide when no rule applies: a proxied tool's server's
      switch unless it's `inherit`, else the organization's. `all` (the
      default) allows, `none` denies, `listed` allows only what it lists.

  In a connected app's conversation (ADR 0039) the organization's decision
  comes first and can only get stricter: an app's tool not listed to run
  without asking asks the person, a rule asking `owners` refuses, the role of
  the person adds nothing, what binds members binds someone without a role,
  and with nobody but the app to ask, or nobody at all, asking refuses.

  With nothing configured, every offered tool may be called. A denied tool
  isn't listed; an `ask` tool is, and its calls wait for a person
  (`Bree.Tools.Approvals`). A connected app's conversation lists the same
  tools whoever is acting, or nobody: all but those denied to everyone. Who
  may use one is decided when it's called.

  Owners change it; each change is audited and on the activity feed.
  """

  import Ecto.Query
  require Logger
  alias Bree.{Audit, Repo, Scope}
  alias Bree.Accounts.Principal
  alias Bree.Tools.Context
  alias Bree.Tools.Policy.{Rule, Settings}

  @modes ~w(all none listed)
  @server_modes ~w(inherit all none listed)
  @outcomes ~w(allow deny ask)
  @kinds ~w(front task run)
  @roles ~w(owner member)
  @surfaces ~w(slack api github linear)
  @outsider [nil, "member"]
  @app_surface ~r/^app:[a-z][a-z0-9-]{0,31}$/
  @approvers ~w(person owners)
  @default_timeout 600
  @max_timeout 3600
  @rank %{"deny" => 2, "ask" => 1, "allow" => 0}

  def surfaces, do: @surfaces
  def default_timeout, do: @default_timeout
  def max_timeout, do: @max_timeout

  @type decision :: %{
          outcome: String.t(),
          rule: Rule.t() | nil,
          why: String.t(),
          approvers: String.t() | nil,
          timeout_seconds: pos_integer | nil
        }

  ## Deciding

  @doc """
  The organization's policy as data: its settings, rules and the switches
  of its MCP servers. Load once to decide several tools.
  """
  def load(org_id) do
    Repo.with_org(org_id, fn ->
      %{
        settings: settings(org_id),
        rules: rules(org_id),
        servers:
          Map.new(
            Repo.all(
              from s in Bree.MCP.Server,
                where: s.org_id == ^org_id,
                select: {s.name, %{mode: s.tools_mode, allowed: s.tools_allowed}}
            )
          )
      }
    end)
  end

  @doc """
  The facts a call is decided on: the agent's kind, repository, environment
  and surface, the role of the person it acts for, and whether an extension
  started it.
  """
  def facts(%Context{agent: agent, principal: principal, repository: repo}) do
    task = if agent.kind == "task", do: Repo.get_by(Bree.Tasks.Task, agent_id: agent.id)
    conversation_id = agent.conversation_id || (task && task.conversation_id)

    %{
      kind: agent.kind,
      repository: repo && repo.path,
      environment: task && task.environment,
      role: role(principal),
      extension: extension?(agent, task),
      surface: surface(agent.org_id, conversation_id)
    }
  end

  defp role(%Principal{kind: "human", role: role}), do: role
  defp role(_), do: nil

  defp extension?(%{kind: "run", id: id, org_id: org_id}, _),
    do: Bree.Extensions.Actions.Origins.find(org_id, "agent", id) != nil

  defp extension?(%{org_id: org_id}, %Bree.Tasks.Task{id: id}),
    do: Bree.Extensions.Actions.Origins.find(org_id, "task", id) != nil

  defp extension?(_, _), do: false

  defp surface(_org_id, nil), do: nil

  defp surface(org_id, conversation_id), do: Bree.Surfaces.of(org_id, conversation_id)

  @doc "How a call of `tool` with these facts is decided under `policy` (see `load/1`)."
  @spec decide(map, String.t(), map) :: decision
  def decide(policy, tool, facts) do
    case winner(Enum.filter(policy.rules, &Rule.applies?(&1, tool, facts))) do
      nil ->
        switch(policy, tool)

      rule ->
        %{
          outcome: rule.outcome,
          rule: rule,
          why: "rule #{rule.id} (#{rule.outcome} #{rule.tool}#{conditions_text(rule)})",
          approvers: if(rule.outcome == "ask", do: rule.approvers || "person"),
          timeout_seconds: if(rule.outcome == "ask", do: rule.timeout_seconds || @default_timeout)
        }
    end
  end

  defp winner([]), do: nil

  defp winner(rules),
    do: Enum.max_by(rules, &{Rule.specificity(&1), @rank[&1.outcome]})

  defp switch(policy, tool) do
    {server, local} =
      case String.split(tool, "__", parts: 2) do
        [s, l] -> {s, l}
        _ -> {nil, tool}
      end

    case server && policy.servers[server] do
      %{mode: mode, allowed: allowed} when mode != "inherit" ->
        outcome(
          mode,
          Enum.any?(allowed, &Rule.names?(&1, local)),
          "the #{server} server's switch"
        )

      _ ->
        s = policy.settings
        outcome(s.mode, Enum.any?(s.allowed, &Rule.names?(&1, tool)), "the organization's switch")
    end
  end

  defp outcome("all", _listed, what), do: plain("allow", "#{what} allows every tool")
  defp outcome("none", _listed, what), do: plain("deny", "#{what} allows none")
  defp outcome("listed", true, what), do: plain("allow", "#{what} lists it")
  defp outcome("listed", false, what), do: plain("deny", "#{what} doesn't list it")

  defp plain(outcome, why),
    do: %{outcome: outcome, rule: nil, why: why, approvers: nil, timeout_seconds: nil}

  @doc """
  Decides a call: `:ok`, `{:error, message}` when it's denied, or
  `{:ask, decision}` when a person must approve it first.
  """
  @spec check(Context.t(), String.t(), map) :: :ok | {:error, String.t()} | {:ask, decision}
  def check(%Context{} = ctx, tool, _args) do
    d = verdict(ctx, load(ctx.org.id), tool, facts(ctx))

    case d.outcome do
      "allow" -> :ok
      "ask" -> {:ask, d}
      "deny" -> {:error, "the organization's tool policy doesn't allow #{tool} here: #{d.why}"}
    end
  end

  @doc """
  Which of `names` the caller may see listed: those not denied. In a connected
  app's conversation, those not denied to everyone, whoever is acting.
  """
  def listable(%Context{agent: %{app_id: nil}} = ctx, names), do: usable(ctx, names)

  def listable(%Context{} = ctx, names) do
    policy = load(ctx.org.id)
    facts = facts(ctx)
    MapSet.new(for n <- names, strictest(policy, n, facts, @outsider).outcome != "deny", do: n)
  end

  @doc "Which of `names` the caller may call now, or ask to."
  def usable(%Context{} = ctx, names) do
    policy = load(ctx.org.id)
    facts = facts(ctx)
    MapSet.new(for n <- names, verdict(ctx, policy, n, facts).outcome != "deny", do: n)
  end

  defp verdict(ctx, policy, tool, facts),
    do: called(ctx, tool, decided(ctx, policy, tool, facts))

  defp decided(%Context{agent: %{app_id: nil}}, policy, tool, facts),
    do: decide(policy, tool, facts)

  defp decided(%Context{} = ctx, policy, tool, facts) do
    policy |> strictest(tool, facts, [facts.role | @outsider]) |> in_app(ctx, tool)
  end

  defp strictest(policy, tool, facts, roles) do
    roles
    |> Enum.map(&decide(policy, tool, %{facts | role: &1}))
    |> Enum.max_by(&@rank[&1.outcome])
  end

  defp in_app(%{outcome: "ask"} = d, %{principal: principal}, _tool)
       when is_nil(principal) or principal.kind == "app",
       do: refused(d, "it would ask, and nobody is there to answer")

  defp in_app(%{outcome: "ask", approvers: "owners"} = d, _ctx, _tool),
    do: refused(d, "it would ask the owners, who may not see this conversation")

  defp in_app(%{outcome: "allow"} = d, %{principal: %{kind: "human"}} = ctx, tool) do
    if app_tool?(tool) and not listed?(ctx, tool, :tools_without_asking),
      do: %{
        d
        | outcome: "ask",
          why: "the app's tool isn't listed to run without asking",
          approvers: "person",
          timeout_seconds: @default_timeout
      },
      else: d
  end

  defp in_app(d, _ctx, _tool), do: d

  defp called(%Context{agent: %{app_id: nil}}, _tool, d), do: d

  defp called(ctx, tool, d) do
    case app_tool?(tool) && barred(ctx, tool) do
      why when is_binary(why) -> refused(d, why)
      _ -> d
    end
  end

  defp barred(%{principal: nil}, _tool), do: "nobody is directing your work right now"

  defp barred(%{principal: %{kind: "human"}} = ctx, tool) do
    unless listed?(ctx, tool, :tools), do: "only the app may use it, acting as itself"
  end

  defp barred(%{principal: %{kind: "app"}} = ctx, tool) do
    unless listed?(ctx, tool, :unattended_tools),
      do: "the app may use it only while a person is here"
  end

  defp barred(_ctx, _tool), do: "only a person or the app may use it"

  defp refused(d, why), do: %{d | outcome: "deny", why: why, approvers: nil, timeout_seconds: nil}

  defp app_tool?(tool), do: String.contains?(tool, "__")

  defp listed?(%Context{org: org, agent: agent}, tool, list) do
    [_server, local] = String.split(tool, "__", parts: 2)

    access =
      Repo.with_org(org.id, fn ->
        Repo.get_by(Bree.Apps.Access, org_id: org.id, app_id: agent.app_id)
      end)

    access != nil and local in Map.fetch!(access, list)
  end

  ## Settings and switches

  @doc "The organization's switch, its default when unset."
  def settings(org_id) do
    Repo.with_org(org_id, fn -> Repo.get(Settings, org_id) end) || %Settings{org_id: org_id}
  end

  @doc "Sets the organization's switch, for an owner: `mode` and `allowed`."
  def put_settings(%Scope{org: org, principal: %{role: "owner"} = principal}, attrs) do
    Repo.with_org(org.id, fn ->
      current = settings(org.id)

      with {:ok, mode} <- mode(attrs["mode"] || current.mode, @modes),
           {:ok, allowed} <- patterns(Map.get(attrs, "allowed", current.allowed)) do
        changes =
          %{mode: mode, allowed: allowed}
          |> Enum.reject(fn {k, v} -> Map.get(current, k) == v end)
          |> Map.new()

        saved =
          current
          |> Ecto.Changeset.change(changes)
          |> then(
            &if Ecto.get_meta(current, :state) == :loaded,
              do: Repo.update!(&1),
              else: Repo.insert!(&1)
          )

        if changes != %{},
          do:
            changed(org.id, principal, "settings_changed", %{mode: mode, allowed: allowed}, nil,
              summary: "the organization's switch: #{switch_text(mode, allowed)}"
            )

        {:ok, saved}
      end
    end)
  end

  def put_settings(_scope, _attrs), do: {:error, :not_an_owner}

  @doc "Sets a server's switch, for an owner: `mode` (`inherit` too) and `allowed`, its tools' own names."
  def put_server(%Scope{org: org, principal: %{role: "owner"} = principal}, name, attrs) do
    Repo.with_org(org.id, fn ->
      with {:ok, server} <- Bree.MCP.Servers.fetch(org.id, name),
           {:ok, mode} <- mode(attrs["mode"] || server.tools_mode, @server_modes),
           {:ok, allowed} <- names(Map.get(attrs, "allowed", server.tools_allowed)) do
        if {mode, allowed} != {server.tools_mode, server.tools_allowed} do
          server
          |> Ecto.Changeset.change(tools_mode: mode, tools_allowed: allowed)
          |> Repo.update!()

          changed(
            org.id,
            principal,
            "server_switch_changed",
            %{server: name, mode: mode, allowed: allowed},
            server,
            summary: "the #{name} server's switch: #{switch_text(mode, allowed)}"
          )
        end

        {:ok, Repo.get!(Bree.MCP.Server, server.id)}
      end
    end)
  end

  def put_server(_scope, _name, _attrs), do: {:error, :not_an_owner}

  defp switch_text("listed", allowed), do: "only " <> Enum.join(allowed, ", ")
  defp switch_text(mode, _), do: mode

  defp mode(m, modes) do
    if m in modes,
      do: {:ok, m},
      else: {:error, {:invalid, "mode is one of #{Enum.join(modes, ", ")}"}}
  end

  @tool_pattern ~r/^(\*|[A-Za-z0-9_.-]+__\*|[A-Za-z0-9_.-]{1,128})$/
  @tool_name ~r/^[A-Za-z0-9_.-]{1,128}$/

  @doc "Whether `pattern` is a tool's name, `<server>__*` or `*`."
  def pattern?(pattern), do: is_binary(pattern) and pattern =~ @tool_pattern

  defp patterns(list), do: list_of(list, @tool_pattern, "a tool's name or <server>__*")
  defp names(list), do: list_of(list, @tool_name, "a tool's name")

  defp list_of(list, re, what) when is_list(list) do
    if Enum.all?(list, &(is_binary(&1) and &1 =~ re)),
      do: {:ok, list |> Enum.uniq() |> Enum.sort()},
      else: {:error, {:invalid, "each entry of allowed is #{what}"}}
  end

  defp list_of(_, _, _), do: {:error, {:invalid, "allowed is a list"}}

  ## Rules

  @doc "The organization's rules, oldest first."
  def rules(org_id) do
    Repo.with_org(org_id, fn ->
      Repo.all(
        from r in Rule, where: r.org_id == ^org_id, order_by: [asc: r.inserted_at, asc: r.id]
      )
    end)
  end

  @doc "Adds a rule, for an owner."
  def add_rule(%Scope{org: org, principal: %{role: "owner"} = principal}, attrs) do
    Repo.with_org(org.id, fn ->
      with {:ok, fields} <- rule_fields(org.id, attrs) do
        rule =
          Repo.insert!(
            struct(Rule, Map.merge(fields, %{org_id: org.id, created_by_id: principal.id}))
          )

        changed(org.id, principal, "rule_added", rule_view(rule), rule,
          summary: "added: " <> rule_text(rule)
        )

        {:ok, rule}
      end
    end)
  end

  def add_rule(_scope, _attrs), do: {:error, :not_an_owner}

  @doc "Removes a rule, for an owner."
  def remove_rule(%Scope{org: org, principal: %{role: "owner"} = principal}, id) do
    Repo.with_org(org.id, fn ->
      with {:ok, id} <- Ecto.UUID.cast(id || ""),
           %Rule{} = rule <- Repo.get_by(Rule, id: id, org_id: org.id) do
        Repo.delete!(rule)

        changed(org.id, principal, "rule_removed", rule_view(rule), rule,
          summary: "removed: " <> rule_text(rule)
        )

        {:ok, rule}
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  def remove_rule(_scope, _id), do: {:error, :not_an_owner}

  @doc false
  def rule_fields(org_id, attrs) do
    with {:ok, tool} <- tool_pattern(attrs["tool"]),
         {:ok, outcome} <- one_of(attrs["outcome"], @outcomes, "outcome"),
         {:ok, kinds} <- subset(attrs["kinds"], @kinds, "kinds"),
         {:ok, roles} <- subset(attrs["roles"], @roles, "roles"),
         {:ok, surfaces} <- surfaces(attrs["surfaces"]),
         {:ok, repos} <- repositories(org_id, attrs["repositories"]),
         {:ok, envs} <- strings(attrs["environments"], "environments"),
         {:ok, extension} <- extension(attrs["extension"]),
         {:ok, approvers, timeout} <- ask_fields(outcome, attrs) do
      {:ok,
       %{
         tool: tool,
         outcome: outcome,
         kinds: kinds,
         roles: roles,
         surfaces: surfaces,
         repositories: repos,
         environments: envs,
         extension: extension,
         approvers: approvers,
         timeout_seconds: timeout
       }}
    end
  end

  defp tool_pattern(t) when is_binary(t) do
    if t =~ @tool_pattern,
      do: {:ok, t},
      else: {:error, {:invalid, "tool is a tool's name, <server>__* or *"}}
  end

  defp tool_pattern(_), do: {:error, {:invalid, "name the tool: a tool's name, <server>__* or *"}}

  defp one_of(v, list, what) do
    if v in list,
      do: {:ok, v},
      else: {:error, {:invalid, "#{what} is one of #{Enum.join(list, ", ")}"}}
  end

  defp subset(nil, _list, _what), do: {:ok, []}

  defp subset(values, list, what) when is_list(values) do
    if Enum.all?(values, &(&1 in list)),
      do: {:ok, values |> Enum.uniq() |> Enum.sort()},
      else: {:error, {:invalid, "#{what} are #{Enum.join(list, ", ")}"}}
  end

  defp subset(_, _, what), do: {:error, {:invalid, "#{what} is a list"}}

  defp surfaces(values) do
    apps = if is_list(values), do: Enum.filter(values, &app_surface?/1), else: []

    case subset(values, @surfaces ++ apps, "surfaces") do
      {:error, {:invalid, message}} -> {:error, {:invalid, message <> " or app:<name>"}}
      ok -> ok
    end
  end

  defp app_surface?(value), do: is_binary(value) and value =~ @app_surface

  defp strings(nil, _), do: {:ok, []}

  defp strings(values, what) when is_list(values) do
    if Enum.all?(values, &(is_binary(&1) and &1 != "")),
      do: {:ok, values |> Enum.uniq() |> Enum.sort()},
      else: {:error, {:invalid, "#{what} is a list of names"}}
  end

  defp strings(_, what), do: {:error, {:invalid, "#{what} is a list"}}

  defp repositories(org_id, values) do
    with {:ok, paths} <- strings(values, "repositories") do
      Enum.reduce_while(paths, {:ok, []}, fn path, {:ok, acc} ->
        case Bree.Git.get_repository(org_id, path) do
          {:ok, repo} -> {:cont, {:ok, [repo.path | acc]}}
          _ -> {:halt, {:error, {:unknown_repository, path}}}
        end
      end)
      |> then(fn
        {:ok, l} -> {:ok, Enum.sort(Enum.uniq(l))}
        e -> e
      end)
    end
  end

  defp extension(v) when is_boolean(v) or is_nil(v), do: {:ok, v}
  defp extension(_), do: {:error, {:invalid, "extension is true, false or null"}}

  defp ask_fields("ask", attrs) do
    with {:ok, approvers} <- one_of(attrs["approvers"] || "person", @approvers, "approvers") do
      case attrs["timeout_seconds"] do
        nil ->
          {:ok, approvers, nil}

        t when is_integer(t) and t >= 10 and t <= @max_timeout ->
          {:ok, approvers, t}

        _ ->
          {:error,
           {:invalid, "timeout_seconds is a number of seconds from 10 to #{@max_timeout}"}}
      end
    end
  end

  defp ask_fields(_outcome, attrs) do
    if attrs["approvers"] || attrs["timeout_seconds"],
      do: {:error, {:invalid, "approvers and timeout_seconds are for ask rules"}},
      else: {:ok, nil, nil}
  end

  ## Explaining

  @doc """
  How a call would be decided, for people checking their policy: `attrs`
  give the tool and the facts (`kind`, `repository`, `environment`, `role`,
  `extension`, `surface`).
  """
  def explain(%Scope{org: org}, attrs) do
    with {:ok, tool} <- tool_name(attrs["tool"]),
         {:ok, kind} <- one_of(attrs["kind"], @kinds, "kind") do
      facts = %{
        kind: kind,
        repository: attrs["repository"],
        environment: attrs["environment"],
        role: attrs["role"],
        extension: attrs["extension"] == true,
        surface: attrs["surface"]
      }

      {:ok, decide(load(org.id), tool, facts)}
    end
  end

  defp tool_name(t) when is_binary(t) do
    if t =~ @tool_name, do: {:ok, t}, else: {:error, {:invalid, "tool is a tool's name"}}
  end

  defp tool_name(_), do: {:error, {:invalid, "name the tool"}}

  @doc "A decision as the API shows it."
  def decision_view(d),
    do: %{
      outcome: d.outcome,
      rule: d.rule && rule_view(d.rule),
      why: d.why,
      approvers: d.approvers,
      timeout_seconds: d.timeout_seconds
    }

  ## Views

  @doc "The organization's policy as the API shows it, with the tools it governs."
  def view(org_id) do
    policy = load(org_id)

    %{
      settings: %{mode: policy.settings.mode, allowed: policy.settings.allowed},
      servers:
        for(
          {name, s} <- Enum.sort(policy.servers),
          do: %{name: name, mode: s.mode, allowed: s.allowed}
        ),
      rules: Enum.map(policy.rules, &rule_view/1),
      tools:
        Enum.map(Bree.Tools.registry(), &%{name: &1.name(), source: "bree"}) ++
          for(
            s <- Bree.MCP.Servers.list(org_id),
            t <- Bree.MCP.Servers.cached_tools(s),
            do: %{name: t.name, source: s.name}
          )
    }
  end

  @doc "A rule as the API shows it."
  def rule_view(%Rule{} = r) do
    {tool, conditions} = Rule.specificity(r)

    %{
      id: r.id,
      tool: r.tool,
      outcome: r.outcome,
      kinds: r.kinds,
      repositories: r.repositories,
      environments: r.environments,
      roles: r.roles,
      surfaces: r.surfaces,
      extension: r.extension,
      approvers: r.approvers,
      timeout_seconds: r.timeout_seconds,
      specificity: [tool, conditions],
      created_by: r.created_by_id,
      created_at: r.inserted_at
    }
  end

  defp rule_text(r), do: "#{r.outcome} #{r.tool}#{conditions_text(r)}"

  defp conditions_text(r) do
    parts =
      [
        {"kinds", r.kinds},
        {"repositories", r.repositories},
        {"environments", r.environments},
        {"roles", r.roles},
        {"surfaces", r.surfaces}
      ]
      |> Enum.reject(fn {_, v} -> v == [] end)
      |> Enum.map(fn {k, v} -> "#{k} #{Enum.join(v, ", ")}" end)

    parts =
      case r.extension do
        nil -> parts
        true -> parts ++ ["started by an extension"]
        false -> parts ++ ["not started by an extension"]
      end

    if parts == [], do: "", else: " for " <> Enum.join(parts, "; ")
  end

  defp changed(org_id, principal, change, data, subject, summary: summary) do
    Audit.record!(org_id, "tool_policy." <> change,
      principal_id: principal.id,
      subject: subject,
      data: data
    )

    Bree.Activity.publish(org_id, "tools.policy_changed", %{
      change: change,
      by: principal.name,
      summary: summary
    })

    Logger.info("tool policy #{change}", org_id: org_id, principal_id: principal.id)
  end
end
