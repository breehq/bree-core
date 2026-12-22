defmodule Bree.Network do
  @moduledoc """
  Which hosts agents' sandboxes may reach (ADR 0033). An agent's egress policy
  is, in this order of precedence:

    1. Bree's own destinations: the model API, the tool gateway, the git gateway;
    2. the hosts of secrets granted to agents, with their credentials (ADR 0025);
    3. the organization's baseline rules for the agent's kind and repository;
    4. its environment's requests, each within the organization's ceiling;
    5. access people approved for its task.

  An agent in a connected app's conversation gets only the first, without the
  git gateway (ADR 0039).

  A host and port allowed by an earlier source is never written again by a
  later one, so each has exactly one rule. The organization owns 1, 3 and the
  ceiling; the repository owns 4. Nothing is defined in both places.

  Owners change the baseline and the settings. Each change is audited, shown
  on the activity feed, and written into every running sandbox's policy.
  """

  import Ecto.Query
  require Logger
  alias Bree.{Audit, Repo, Scope}
  alias Bree.Network.{Allow, Host, Presets, Rule, Settings}

  @kinds ~w(front task run)

  def kinds, do: @kinds

  ## Settings

  @doc "The organization's network settings, its defaults when unset."
  def settings(org_id) do
    Repo.with_org(org_id, fn -> Repo.get(Settings, org_id) end) || %Settings{org_id: org_id}
  end

  @doc """
  Changes the organization's settings, for an owner. `attrs` may hold
  `ceiling`, `member_ceiling` (lists of host patterns) and `requests`
  (`enabled`, `kinds`, `repositories`); `open: true` allows `*` in a ceiling.
  """
  def put_settings(%Scope{org: org, principal: %{role: "owner"} = principal}, attrs) do
    Repo.with_org(org.id, fn ->
      current = settings(org.id)

      with {:ok, changes} <- settings_changes(org.id, current, attrs) do
        {:ok, saved} =
          Repo.transact(fn -> {:ok, save_settings(org, principal, current, changes)} end)

        {:ok, saved}
      end
    end)
  end

  def put_settings(_scope, _attrs), do: {:error, :not_an_owner}

  defp save_settings(org, principal, current, changes) do
    saved =
      current
      |> Ecto.Changeset.change(changes)
      |> then(
        &if Ecto.get_meta(current, :state) == :loaded,
          do: Repo.update!(&1),
          else: Repo.insert!(&1)
      )

    if changes != %{} do
      Audit.record!(org.id, "network.settings_changed",
        principal_id: principal.id,
        data: settings_view(saved)
      )

      Bree.Activity.publish(org.id, "network.changed", %{
        change: "settings",
        by: principal.name,
        open: "*" in saved.ceiling or "*" in saved.member_ceiling,
        summary: settings_summary(changes)
      })

      Logger.info("network settings changed",
        org_id: org.id,
        principal_id: principal.id,
        changed: Map.keys(changes)
      )

      if Map.has_key?(changes, :ceiling), do: refresh(org.id)
    end

    saved
  end

  defp settings_changes(org_id, current, attrs) do
    open = attrs["open"] == true

    with {:ok, ceiling} <- patterns(attrs, "ceiling", current.ceiling, open),
         {:ok, member} <- patterns(attrs, "member_ceiling", current.member_ceiling, open),
         {:ok, requests} <- requests_settings(org_id, current, attrs["requests"]) do
      changes =
        %{ceiling: ceiling, member_ceiling: member}
        |> Map.merge(requests)
        |> Enum.reject(fn {k, v} -> Map.get(current, k) == v end)
        |> Map.new()

      {:ok, changes}
    end
  end

  defp patterns(attrs, key, current, open) do
    case Map.fetch(attrs, key) do
      :error ->
        {:ok, current}

      {:ok, list} when is_list(list) ->
        with {:ok, hosts} <- normalize_hosts(list, key) do
          if "*" in hosts and not open,
            do:
              {:error,
               {:invalid,
                "#{key} * lets every host through, the cluster's internal names included; say so explicitly (--open, or \"open\": true) to allow it"}},
            else: {:ok, hosts}
        end

      {:ok, _} ->
        {:error, {:invalid, "#{key} is a list of host patterns"}}
    end
  end

  defp normalize_hosts(list, key) do
    Enum.reduce_while(list, {:ok, []}, fn h, {:ok, acc} ->
      case Host.normalize(h) do
        {:ok, h} -> {:cont, {:ok, [h | acc]}}
        {:error, e} -> {:halt, {:error, {:invalid, "#{key}: #{e}"}}}
      end
    end)
    |> then(fn
      {:ok, hs} -> {:ok, hs |> Enum.uniq() |> Enum.sort()}
      e -> e
    end)
  end

  defp requests_settings(_org_id, _current, nil), do: {:ok, %{}}

  defp requests_settings(org_id, current, %{} = r) do
    with {:ok, enabled} <- boolean(Map.get(r, "enabled", current.requests_enabled)),
         {:ok, kinds} <- kinds(Map.get(r, "kinds", current.request_kinds)),
         {:ok, repos} <-
           repositories(org_id, Map.get(r, "repositories", current.request_repositories)) do
      {:ok, %{requests_enabled: enabled, request_kinds: kinds, request_repositories: repos}}
    end
  end

  defp requests_settings(_, _, _), do: {:error, {:invalid, "requests is an object"}}

  defp boolean(b) when is_boolean(b), do: {:ok, b}
  defp boolean(_), do: {:error, {:invalid, "requests.enabled is true or false"}}

  defp kinds(list) when is_list(list) and list != [] do
    if Enum.all?(list, &(&1 in @kinds)),
      do: {:ok, list |> Enum.uniq() |> Enum.sort()},
      else: {:error, {:invalid, "kinds are front, task or run"}}
  end

  defp kinds(_), do: {:error, {:invalid, "name at least one kind of agent: front, task or run"}}

  defp repositories(_org_id, nil), do: {:ok, []}

  defp repositories(org_id, list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn path, {:ok, acc} ->
      case is_binary(path) && Bree.Git.get_repository(org_id, path) do
        {:ok, repo} -> {:cont, {:ok, [repo.path | acc]}}
        _ -> {:halt, {:error, {:unknown_repository, path}}}
      end
    end)
    |> then(fn
      {:ok, paths} -> {:ok, paths |> Enum.uniq() |> Enum.sort()}
      e -> e
    end)
  end

  defp repositories(_, _), do: {:error, {:invalid, "repositories is a list"}}

  defp settings_summary(changes) do
    Enum.map_join(changes, "; ", fn
      {:ceiling, []} -> "ceiling cleared"
      {:ceiling, c} -> "ceiling: " <> Enum.join(c, ", ")
      {:member_ceiling, []} -> "member ceiling cleared"
      {:member_ceiling, c} -> "member ceiling: " <> Enum.join(c, ", ")
      {:requests_enabled, true} -> "agents may ask for access"
      {:requests_enabled, false} -> "agents may not ask for access"
      {:request_kinds, k} -> "requests from " <> Enum.join(k, ", ") <> " agents"
      {:request_repositories, []} -> "requests in every repository"
      {:request_repositories, r} -> "requests in " <> Enum.join(r, ", ")
    end)
  end

  @doc "The settings as the API shows them."
  def settings_view(%Settings{} = s),
    do: %{
      ceiling: s.ceiling,
      member_ceiling: s.member_ceiling,
      requests: %{
        enabled: s.requests_enabled,
        kinds: s.request_kinds,
        repositories: s.request_repositories
      }
    }

  @doc "The organization's network policy as the API shows it: settings, baseline rules and presets."
  def view(org_id),
    do: %{
      settings: settings_view(settings(org_id)),
      rules: Enum.map(rules(org_id), &rule_view/1),
      presets:
        Enum.map(Presets.all(), &Map.take(&1, [:name, :description, :hosts, :ports, :mode]))
    }

  ## Baseline rules

  @doc "The organization's baseline rules, oldest first."
  def rules(org_id) do
    Repo.with_org(org_id, fn ->
      Repo.all(
        from r in Rule, where: r.org_id == ^org_id, order_by: [asc: r.inserted_at, asc: r.id]
      )
    end)
  end

  @doc """
  What every new organization starts with: the package registries for task
  and run agents. Front agents answer questions and install nothing.
  """
  def put_defaults(org_id),
    do: Repo.insert!(%Rule{org_id: org_id, preset: "package-registries", kinds: ["task", "run"]})

  @doc """
  Adds a baseline rule, for an owner: `preset`, or `hosts` with optional
  `ports` and `mode`; `kinds` (task and run by default); `repositories` (all
  when empty); `open: true` to name `*`.
  """
  def add_rule(%Scope{org: org, principal: %{role: "owner"} = principal}, attrs) do
    Repo.with_org(org.id, fn ->
      with {:ok, fields} <- rule_fields(org.id, attrs) do
        rule =
          Repo.insert!(
            struct(Rule, Map.merge(fields, %{org_id: org.id, created_by_id: principal.id}))
          )

        rule_changed(org.id, principal, "rule_added", rule)
        {:ok, rule}
      end
    end)
  end

  def add_rule(_scope, _attrs), do: {:error, :not_an_owner}

  @doc "Removes a baseline rule, for an owner."
  def remove_rule(%Scope{org: org, principal: %{role: "owner"} = principal}, id) do
    Repo.with_org(org.id, fn ->
      case Ecto.UUID.cast(id || "") do
        {:ok, id} ->
          case Repo.get_by(Rule, id: id, org_id: org.id) do
            nil ->
              {:error, :not_found}

            rule ->
              Repo.delete!(rule)
              rule_changed(org.id, principal, "rule_removed", rule)
              {:ok, rule}
          end

        :error ->
          {:error, :not_found}
      end
    end)
  end

  def remove_rule(_scope, _id), do: {:error, :not_an_owner}

  defp rule_changed(org_id, principal, change, rule) do
    view = rule_view(rule)

    Audit.record!(org_id, "network." <> change,
      principal_id: principal.id,
      subject: rule,
      data: view
    )

    Bree.Activity.publish(org_id, "network.changed", %{
      change: change,
      by: principal.name,
      open: change == "rule_added" and "*" in Rule.allow(rule).hosts,
      summary: rule_summary(rule)
    })

    Logger.info("network baseline #{change}", org_id: org_id, rule_id: rule.id)
    refresh(org_id)
  end

  @doc false
  def rule_fields(org_id, attrs) do
    with {:ok, kinds} <- kinds(Map.get(attrs, "kinds") || ["task", "run"]),
         {:ok, repos} <- repositories(org_id, attrs["repositories"]) do
      base = %{kinds: kinds, repositories: repos}

      case attrs do
        %{"preset" => name} when is_binary(name) ->
          cond do
            Enum.any?(~w(hosts ports mode open), &Map.has_key?(attrs, &1)) ->
              {:error, {:invalid, "a rule names a preset or its own hosts, not both"}}

            Presets.get(name) == nil ->
              {:error,
               {:invalid, "no preset #{name}; there are: #{Enum.join(Presets.names(), ", ")}"}}

            true ->
              {:ok, Map.merge(base, %{preset: name, hosts: [], ports: [], mode: nil})}
          end

        _ ->
          case Allow.normalize(attrs, open: attrs["open"] == true) do
            {:ok, a} ->
              {:ok,
               Map.merge(base, %{
                 preset: nil,
                 hosts: a["hosts"],
                 ports: a["ports"],
                 mode: a["mode"]
               })}

            {:error, e} ->
              {:error, {:invalid, e}}
          end
      end
    end
  end

  @doc "A rule as the API shows it, with its preset's hosts."
  def rule_view(%Rule{} = r) do
    a = Rule.allow(r)

    %{
      id: r.id,
      preset: r.preset,
      hosts: a.hosts,
      ports: a.ports,
      mode: a.mode,
      kinds: r.kinds,
      repositories: r.repositories,
      open: "*" in a.hosts,
      created_by: r.created_by_id,
      created_at: r.inserted_at
    }
  end

  defp rule_summary(r) do
    a = Rule.allow(r)
    what = if r.preset, do: "preset #{r.preset}", else: Enum.join(a.hosts, ", ")
    where = if r.repositories == [], do: "", else: " in " <> Enum.join(r.repositories, ", ")

    "#{what} (#{a.mode}, ports #{Enum.join(a.ports, ", ")}) for #{Enum.join(r.kinds, ", ")} agents#{where}"
  end

  ## Environments' requests

  @doc """
  An environment's `network` section, as the builder reports it, normalized:
  `{:ok, [allow]}`, or why it can't be used.
  """
  def requested(nil), do: {:ok, []}
  def requested(%{"allow" => nil}), do: {:ok, []}

  def requested(%{"allow" => list}) when is_list(list) do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {a, i}, {:ok, acc} ->
      case is_map(a) && Allow.normalize(a, star: :checked_later, where: "network.allow[#{i}]") do
        {:ok, a} -> {:cont, {:ok, [a | acc]}}
        {:error, e} -> {:halt, {:error, e}}
        false -> {:halt, {:error, "network.allow[#{i}] is an object"}}
      end
    end)
    |> then(fn
      {:ok, l} -> {:ok, Enum.reverse(l)}
      e -> e
    end)
  end

  def requested(%{} = n) when map_size(n) == 0, do: {:ok, []}
  def requested(_), do: {:error, "network is {allow: [...]}"}

  @doc """
  The hosts an environment requests that the organization's ceiling doesn't
  cover, each with where it is: `[%{path, host}]`.
  """
  def outside_ceiling(org_id, allows) do
    ceiling = settings(org_id).ceiling

    for {a, i} <- Enum.with_index(allows),
        {h, j} <- Enum.with_index(a["hosts"]),
        not Host.covered?(ceiling, h),
        do: %{path: "network.allow[#{i}].hosts[#{j}]", host: h}
  end

  @doc "Why a host outside the ceiling is refused, in words that say what to do."
  def ceiling_message(host),
    do:
      "#{host} isn't within the organization's network ceiling, so an environment can't request it; an owner can allow it with: bree network ceiling add #{host}"

  @doc """
  Checks an environment's network section against the organization: `:ok`,
  or `{:error, message}` naming each host and the setting.
  """
  def check_environment(org_id, environment, network) do
    with {:ok, allows} <- requested(network) do
      case outside_ceiling(org_id, allows) do
        [] ->
          :ok

        outside ->
          {:error,
           "the #{environment} environment requests network access the organization doesn't allow: " <>
             Enum.map_join(outside, "; ", &"#{&1.path}: #{ceiling_message(&1.host)}")}
      end
    else
      {:error, e} -> {:error, "the #{environment} environment's network section is invalid: #{e}"}
    end
  end

  @doc """
  Adds the ceiling's refusals to the builder's validation of each environment
  (`%{"name", "problems", "network"}`), so a definition that asks too much
  fails validation.
  """
  def with_ceiling(org_id, envs) do
    Enum.map(envs, fn env ->
      problems =
        case requested(env["network"]) do
          {:ok, allows} ->
            for o <- outside_ceiling(org_id, allows),
                do: %{"path" => o.path, "message" => ceiling_message(o.host)}

          {:error, _} ->
            []
        end

      Map.update(env, "problems", problems, &(&1 ++ problems))
    end)
  end

  ## Composing an agent's policy

  @doc """
  The agent's egress policy: Bree's `fixed` rules (`[{source, rule}]`), then
  its baseline rules, its environment's requests and its grants (see
  `Bree.Network.Policy`). Options: `build`, a build it's moving into, instead
  of its task's; `strict` (default true), whether an environment request
  outside the ceiling fails, or is left out and listed in `refused`.
  """
  def compose(agent, repo, fixed, opts \\ [])

  def compose(%Bree.Agents.Agent{app_id: app_id}, _repo, fixed, _opts) when app_id != nil do
    {:ok, composed} = Bree.Network.Policy.compose(fixed, [])
    {:ok, Map.put(composed, :refused, [])}
  end

  def compose(%Bree.Agents.Agent{} = agent, repo, fixed, opts) do
    path = repo && repo.path

    baseline =
      for r <- rules(agent.org_id),
          Rule.applies?(r, agent.kind, path),
          do: {rule_source(r), Rule.allow(r)}

    with {:ok, env, refused} <- environment(agent, opts),
         {:ok, composed} <- Bree.Network.Policy.compose(fixed, baseline ++ env ++ grants(agent)) do
      {:ok, Map.put(composed, :refused, refused)}
    else
      {:error, %Bree.Agents.SetupError{}} = e ->
        e

      {:error, message} ->
        {:error, %Bree.Agents.SetupError{code: "network_refused", message: message}}
    end
  end

  defp rule_source(%Rule{preset: nil} = r), do: %{type: "baseline", rule_id: r.id}
  defp rule_source(%Rule{preset: p} = r), do: %{type: "preset", name: p, rule_id: r.id}

  defp environment(%Bree.Agents.Agent{kind: "task"} = agent, opts) do
    case opts[:build] || task_build(agent) do
      %Bree.Builds.Build{network: network} = build when is_map(network) ->
        environment(agent.org_id, build, network, Keyword.get(opts, :strict, true))

      _ ->
        {:ok, [], []}
    end
  end

  defp environment(_agent, _opts), do: {:ok, [], []}

  defp environment(org_id, build, network, strict) do
    case requested(network) do
      {:ok, allows} ->
        outside = outside_ceiling(org_id, allows)

        if outside != [] and strict do
          {:error, elem(check_environment(org_id, build.environment, network), 1)}
        else
          refused = for o <- outside, do: Map.put(o, :environment, build.environment)
          out = MapSet.new(outside, & &1.path)

          sources =
            for {a, i} <- Enum.with_index(allows),
                hosts =
                  for(
                    {h, j} <- Enum.with_index(a["hosts"]),
                    not MapSet.member?(out, "network.allow[#{i}].hosts[#{j}]"),
                    do: h
                  ),
                hosts != [] do
              {%{
                 type: "environment",
                 environment: build.environment,
                 build_id: build.id,
                 index: i
               }, %{hosts: hosts, ports: a["ports"], mode: a["mode"]}}
            end

          {:ok, sources, refused}
        end

      {:error, e} when strict ->
        {:error, "the #{build.environment} environment's network section is invalid: #{e}"}

      {:error, e} ->
        {:ok, [], [%{environment: build.environment, path: "network", host: nil, error: e}]}
    end
  end

  defp task_build(agent) do
    with %{build_id: id} when is_binary(id) <-
           Repo.get_by(Bree.Tasks.Task, agent_id: agent.id) do
      Bree.Builds.get(agent.org_id, id)
    end
  end

  defp grants(agent) do
    Repo.all(
      from r in Bree.Network.Request,
        join: a in Bree.Approvals.Approval,
        on: a.id == r.id,
        left_join: t in Bree.Tasks.Task,
        on: t.id == a.task_id,
        where:
          a.agent_id == ^agent.id and a.status == "approved" and a.decision == "task" and
            (is_nil(a.task_id) or t.status != "cancelled"),
        order_by: [asc: a.decided_at],
        select: {r, a.decided_by_id}
    )
    |> Enum.map(fn {r, by} ->
      {%{type: "grant", request_id: r.id, approved_by_id: by},
       %{hosts: r.hosts, ports: r.ports, mode: r.mode}}
    end)
  end

  @doc """
  What the agent's sandbox may reach and why, as the API and the agent's
  `network_policy` tool show it: each rule with its source, what a
  higher-precedence source shadowed, and environment requests the ceiling
  refused.
  """
  def effective(%Bree.Agents.Agent{} = agent) do
    Repo.with_org(agent.org_id, fn ->
      repo = Bree.Agents.Provisioner.repository(agent)

      case Bree.Agents.Provisioner.policy(agent, repo, strict: false) do
        {:ok, _kind, composed} ->
          names = principal_names(composed.entries)

          {:ok,
           %{
             agent_id: agent.id,
             agent_kind: agent.kind,
             repository: repo && repo.path,
             rules:
               Enum.map(composed.entries, fn e ->
                 %{
                   source: source_view(e.source, names),
                   hosts: e.hosts,
                   ports: e.ports,
                   mode: e.mode,
                   credential: e.credential
                 }
               end),
             shadowed:
               Enum.map(composed.shadowed, fn s ->
                 %{
                   host: s.host,
                   port: s.port,
                   source: source_view(s.source, names),
                   by: source_view(s.by, names)
                 }
               end),
             refused:
               Enum.map(composed.refused, fn r ->
                 %{
                   environment: r.environment,
                   path: r.path,
                   host: r.host,
                   why: if(r.host, do: ceiling_message(r.host), else: r[:error])
                 }
               end),
             requests_enabled: Bree.Network.Requests.enabled_for?(agent.org_id, agent.kind, repo)
           }}

        {:error, %Bree.Agents.SetupError{message: m}} ->
          {:error, m}

        {:error, e} ->
          {:error, inspect(e)}
      end
    end)
  end

  defp principal_names(entries) do
    ids = for %{source: %{approved_by_id: id}} <- entries, id, do: id

    Repo.all(from p in Bree.Accounts.Principal, where: p.id in ^ids, select: {p.id, p.name})
    |> Map.new()
  end

  defp source_view(%{type: "bree", name: n} = s, _), do: Map.put(s, :why, "Bree's own: the #{n}")

  defp source_view(%{type: "secret", name: n} = s, _),
    do: Map.put(s, :why, "the secret #{n}, granted to agents")

  defp source_view(%{type: "preset", name: n} = s, _),
    do: Map.put(s, :why, "the organization's baseline: preset #{n}")

  defp source_view(%{type: "baseline"} = s, _),
    do: Map.put(s, :why, "the organization's baseline")

  defp source_view(%{type: "environment", environment: e, index: i} = s, _),
    do: Map.put(s, :why, "the #{e} environment's request, network.allow[#{i}]")

  defp source_view(%{type: "grant", approved_by_id: by} = s, names),
    do:
      s
      |> Map.delete(:approved_by_id)
      |> Map.merge(%{
        approved_by: names[by],
        why: "approved for this task by #{names[by] || "someone"}"
      })

  ## Running sandboxes

  @doc """
  Writes every running agent's egress policy again once the transaction
  commits, after the organization's network changed.
  """
  def refresh(org_id), do: Repo.after_commit(fn -> Bree.Agents.refresh_egress(org_id) end)
end
