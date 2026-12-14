defmodule Bree.Extensions.Manifest do
  @moduledoc """
  What an extension says about itself when asked to `describe` (protocol,
  *Manifest*): validated and normalized here, and the permissions it needs,
  in a fixed vocabulary the core renders for owners. An extension never
  supplies the words an owner approves.
  """

  alias Bree.Extensions.Conditions

  @protocol 2
  @name ~r/^[a-z][a-z0-9-]{1,39}$/
  @ident ~r/^[a-z][a-z0-9_]{0,39}$/
  @tool_name ~r/^[a-z][a-z0-9_]{0,47}$/
  @subscription_id ~r/^[A-Za-z0-9_.:+#-]{1,128}$/
  @sources ~w(github slack bree schedule connector)
  @github_permissions %{
    "pull_requests" => ~w(read write),
    "issues" => ~w(read write),
    "contents" => ~w(read),
    "checks" => ~w(read write),
    "statuses" => ~w(read write),
    "actions" => ~w(read),
    "metadata" => ~w(read),
    "merge" => ~w(write)
  }
  @max_subscriptions 200
  @max_tools 50

  @type t :: map

  @doc "The extension protocol version this core speaks."
  def protocol, do: @protocol

  @doc "Validates a `describe` answer. Returns `{:ok, manifest}` normalized, or `{:error, message}`."
  @spec parse(term) :: {:ok, t} | {:error, String.t()}
  def parse(%{"protocol" => @protocol, "name" => name} = m) when is_binary(name) do
    with :ok <-
           check(
             Regex.match?(@name, name),
             "name #{inspect(name)} must be lowercase letters, digits and dashes"
           ),
         {:ok, state_version} <- positive(m["state_version"] || 1, "state_version"),
         {:ok, instances} <- instances(m["workflow_instances"] || []),
         {:ok, schedules} <- schedules(m["schedules"] || [], instances),
         {:ok, tools} <- tools(m["tools"] || [], instances),
         {:ok, connectors} <- connectors(m["connectors"] || []),
         :ok <- connector_subscriptions(instances, connectors),
         {:ok, permissions} <- permissions(m["permissions"] || %{}),
         :ok <- secrets_declared(connectors, permissions) do
      {:ok,
       %{
         "protocol" => @protocol,
         "name" => name,
         "sdk" => sdk(m["sdk"]),
         "state_version" => state_version,
         "workflow_instances" => instances,
         "schedules" => schedules,
         "tools" => tools,
         "connectors" => connectors,
         "hooks" => [],
         "permissions" => permissions
       }}
    end
  end

  def parse(%{"protocol" => p}) when p != @protocol,
    do: {:error, "protocol #{inspect(p)} isn't supported; this core speaks #{@protocol}"}

  def parse(_), do: {:error, "a manifest needs protocol and name"}

  defp sdk(%{"name" => n, "version" => v}) when is_binary(n) and is_binary(v),
    do: %{"name" => n, "version" => v}

  defp sdk(_), do: nil

  defp instances(list) when is_list(list) do
    with {:ok, instances} <- each(list, &instance/1),
         :ok <- unique(Enum.map(instances, & &1["type"]), "workflow instance type"),
         :ok <-
           check(
             Enum.sum(Enum.map(instances, &length(&1["subscriptions"]))) <= @max_subscriptions,
             "at most #{@max_subscriptions} subscriptions"
           ),
         do: {:ok, instances}
  end

  defp instances(_), do: {:error, "workflow_instances is a list"}

  defp instance(%{"type" => type} = a) when is_binary(type) do
    with :ok <-
           check(
             Regex.match?(@ident, type),
             "workflow instance type #{inspect(type)} must be lowercase letters, digits and underscores"
           ),
         {:ok, subs} <- each(a["subscriptions"] || [], &subscription(type, &1)),
         :ok <- unique(Enum.map(subs, & &1["id"]), "subscription id in #{type}"),
         {:ok, idle} <- idle_expiry(a["idle_expiry_days"], type) do
      {:ok,
       %{"type" => type, "subscriptions" => subs}
       |> then(&if(idle, do: Map.put(&1, "idle_expiry_days", idle), else: &1))}
    end
  end

  defp instance(_), do: {:error, "a workflow instance needs a type"}

  @max_idle_expiry_days 365

  defp idle_expiry(nil, _type), do: {:ok, nil}

  defp idle_expiry(days, _type)
       when is_integer(days) and days >= 1 and days <= @max_idle_expiry_days,
       do: {:ok, days}

  defp idle_expiry(_, type),
    do:
      {:error,
       "workflow instance type #{type}: idle_expiry_days is a whole number of days from 1 to #{@max_idle_expiry_days}"}

  @doc "Each workflow instance type's declared idle period in days, by type."
  @spec idle_expiry(map | nil) :: %{String.t() => pos_integer}
  def idle_expiry(%{"workflow_instances" => instances}),
    do: for(%{"idle_expiry_days" => d, "type" => t} <- instances, into: %{}, do: {t, d})

  def idle_expiry(_), do: %{}

  defp subscription(instance, %{"id" => id, "source" => source, "type" => type, "key" => key} = s)
       when is_binary(id) and is_binary(type) do
    where = s["where"] || %{}
    actions = s["actions"]

    with :ok <-
           check(
             Regex.match?(@subscription_id, id),
             "subscription id #{inspect(id)} in #{instance} must be letters, digits and _.:+#-, at most 128"
           ),
         :ok <-
           check(
             source in @sources,
             "subscription #{id}: source must be one of #{Enum.join(@sources, ", ")}"
           ),
         :ok <-
           check(
             source != "schedule",
             "subscription #{id}: schedules are declared under schedules"
           ),
         :ok <-
           check(type != "" and byte_size(type) <= 100, "subscription #{id}: type is required"),
         :ok <-
           check(
             actions == nil or
               (is_list(actions) and actions != [] and Enum.all?(actions, &is_binary/1)),
             "subscription #{id}: actions is a list of strings"
           ),
         :ok <- prefixed(Conditions.validate(where), "subscription #{id}"),
         :ok <- prefixed(Conditions.validate_key(key), "subscription #{id}") do
      {:ok,
       %{
         "id" => id,
         "source" => source,
         "type" => type,
         "actions" => actions,
         "connector" => if(source == "connector", do: s["connector"] || connector_of(where)),
         "where" => where,
         "key" => key,
         "start" => s["start"] == true,
         "non_members" => s["non_members"] == true
       }}
    end
  end

  defp subscription(instance, _),
    do: {:error, "a subscription in #{instance} needs id, source, type and key"}

  defp connector_of(%{"$connector" => name}) when is_binary(name), do: name
  defp connector_of(_), do: nil

  defp schedules(list, instances) when is_list(list) do
    types = Enum.map(instances, & &1["type"])

    with {:ok, schedules} <- each(list, &schedule(&1, types)),
         :ok <- unique(Enum.map(schedules, & &1["id"]), "schedule id"),
         do: {:ok, schedules}
  end

  defp schedules(_, _), do: {:error, "schedules is a list"}

  defp schedule(
         %{"id" => id, "cron" => cron, "workflow_instance_type" => type, "key" => key} = s,
         types
       )
       when is_binary(id) and is_binary(cron) and is_binary(key) do
    timezone = s["timezone"] || "Etc/UTC"

    with :ok <-
           check(
             Regex.match?(@ident, id),
             "schedule id #{inspect(id)} must be lowercase letters, digits and underscores"
           ),
         {:ok, _} <- cron(cron, id),
         :ok <-
           check(
             timezone_known?(timezone),
             "schedule #{id}: time zone #{inspect(timezone)} isn't known to this core"
           ),
         :ok <- check(type in types, "schedule #{id}: no workflow instance type #{inspect(type)}"),
         :ok <-
           check(
             key != "" and byte_size(key) <= 500 and not String.contains?(key, "{"),
             "schedule #{id}: key is fixed text"
           ) do
      {:ok,
       %{
         "id" => id,
         "cron" => cron,
         "timezone" => timezone,
         "workflow_instance_type" => type,
         "key" => key
       }}
    end
  end

  defp schedule(_, _), do: {:error, "a schedule needs id, cron, workflow_instance_type and key"}

  defp cron(expr, id) do
    case Oban.Cron.Expression.parse(expr) do
      {:ok, %{reboot?: true}} -> {:error, "schedule #{id}: @reboot isn't a schedule"}
      {:ok, parsed} -> {:ok, parsed}
      {:error, _} -> {:error, "schedule #{id}: #{inspect(expr)} isn't a cron expression"}
    end
  end

  defp timezone_known?(tz), do: match?({:ok, _}, DateTime.now(tz))

  defp tools(list, instances) when is_list(list) and length(list) <= @max_tools do
    types = Enum.map(instances, & &1["type"])

    with {:ok, tools} <- each(list, &tool(&1, types)),
         :ok <- unique(Enum.map(tools, & &1["name"]), "tool name"),
         do: {:ok, tools}
  end

  defp tools(_, _), do: {:error, "tools is a list of at most #{@max_tools}"}

  defp tool(%{"name" => name, "description" => desc, "input_schema" => schema} = t, types)
       when is_binary(name) and is_binary(desc) and is_map(schema) do
    scope = t["scope"] || "provenance"

    with :ok <-
           check(
             Regex.match?(@tool_name, name),
             "tool name #{inspect(name)} must be lowercase letters, digits and underscores"
           ),
         :ok <- check(byte_size(desc) in 1..2000, "tool #{name}: description is 1 to 2000 bytes"),
         :ok <-
           check(schema["type"] == "object", "tool #{name}: input_schema is a JSON Schema object"),
         :ok <-
           check(
             scope == "provenance",
             "tool #{name}: only provenance-scoped tools are supported"
           ),
         :ok <-
           check(
             t["workflow_instance_type"] in types,
             "tool #{name}: no workflow instance type #{inspect(t["workflow_instance_type"])}"
           ) do
      {:ok,
       %{
         "name" => name,
         "description" => desc,
         "input_schema" => schema,
         "scope" => scope,
         "workflow_instance_type" => t["workflow_instance_type"]
       }}
    end
  end

  defp tool(_, _),
    do: {:error, "a tool needs name, description, input_schema and workflow_instance_type"}

  defp connectors(list) when is_list(list) do
    with {:ok, connectors} <- each(list, &connector/1),
         :ok <- unique(Enum.map(connectors, & &1["name"]), "connector name"),
         do: {:ok, connectors}
  end

  defp connectors(_), do: {:error, "connectors is a list"}

  defp connector(%{"name" => name, "secret" => secret, "verify" => %{} = v} = c)
       when is_binary(name) and is_binary(secret) do
    signed = v["signed"] || "{body}"

    with :ok <-
           check(
             Regex.match?(@ident, name),
             "connector name #{inspect(name)} must be lowercase letters, digits and underscores"
           ),
         :ok <-
           check(
             v["algorithm"] in ["sha256", "sha1", "sha512"],
             "connector #{name}: algorithm is sha256, sha1 or sha512"
           ),
         :ok <-
           check(
             v["encoding"] in ["hex", "base64"],
             "connector #{name}: encoding is hex or base64"
           ),
         :ok <-
           check(
             is_binary(v["header"]) and v["header"] != "",
             "connector #{name}: verify needs the signature header"
           ),
         :ok <-
           check(
             signed in [
               "{body}",
               "{timestamp}.{body}",
               "{timestamp}:{body}",
               "v0:{timestamp}:{body}"
             ],
             "connector #{name}: signed is {body} or a timestamp with the body"
           ),
         :ok <-
           check(
             not String.contains?(signed, "{timestamp}") or is_binary(v["timestamp_header"]),
             "connector #{name}: a signed timestamp needs timestamp_header"
           ),
         :ok <-
           check(
             is_nil(v["tolerance_s"]) or
               (is_integer(v["tolerance_s"]) and v["tolerance_s"] in 1..3600),
             "connector #{name}: tolerance_s is 1 to 3600 seconds"
           ),
         :ok <-
           check(
             is_nil(v["prefix"]) or is_binary(v["prefix"]),
             "connector #{name}: prefix is text"
           ),
         {:ok, delivery_id} <- locator(c["delivery_id"], "delivery_id", name),
         {:ok, type} <- locator(c["type"], "type", name),
         {:ok, action} <- locator(c["action"], "action", name) do
      {:ok,
       %{
         "name" => name,
         "secret" => secret,
         "verify" => %{
           "algorithm" => v["algorithm"],
           "encoding" => v["encoding"],
           "header" => String.downcase(v["header"]),
           "prefix" => v["prefix"] || "",
           "signed" => signed,
           "timestamp_header" => v["timestamp_header"] && String.downcase(v["timestamp_header"]),
           "tolerance_s" => v["tolerance_s"] || 300
         },
         "delivery_id" => delivery_id,
         "type" => type,
         "action" => action,
         "max_bytes" => min(c["max_bytes"] || 1_048_576, 5_000_000)
       }}
    end
  end

  defp connector(_), do: {:error, "a connector needs name, secret and verify"}

  defp locator(nil, _, _), do: {:ok, nil}

  defp locator(%{"header" => h}, _, _) when is_binary(h),
    do: {:ok, %{"header" => String.downcase(h)}}

  defp locator(%{"path" => p}, what, name) when is_binary(p) do
    case Conditions.validate_path(p) do
      :ok -> {:ok, %{"path" => p}}
      {:error, m} -> {:error, "connector #{name}: #{what}: #{m}"}
    end
  end

  defp locator(_, what, name), do: {:error, "connector #{name}: #{what} is {header} or {path}"}

  defp connector_subscriptions(instances, connectors) do
    names = Enum.map(connectors, & &1["name"])

    instances
    |> Enum.flat_map(& &1["subscriptions"])
    |> Enum.find_value(:ok, fn
      %{"source" => "connector", "connector" => c, "id" => id} ->
        if c in names, do: false, else: {:error, "subscription #{id}: no connector #{inspect(c)}"}

      _ ->
        false
    end)
  end

  defp secrets_declared(connectors, permissions) do
    declared = Enum.map(permissions["secrets"], & &1["name"])

    Enum.find_value(connectors, :ok, fn c ->
      if c["secret"] in declared,
        do: false,
        else:
          {:error, "connector #{c["name"]}: secret #{c["secret"]} isn't in permissions.secrets"}
    end)
  end

  @doc """
  Validates the permissions vocabulary. Everything absent is denied: the
  result has every key, at its most restrictive.
  """
  @spec permissions(term) :: {:ok, map} | {:error, String.t()}
  def permissions(%{} = p) do
    known = ~w(repositories github tasks agents slack people secrets)

    with :ok <-
           check(
             Enum.all?(Map.keys(p), &(&1 in known)),
             "permissions: unknown key; known: #{Enum.join(known, ", ")}"
           ),
         {:ok, repos} <- repositories(p["repositories"]),
         {:ok, github} <- github(p["github"] || %{}),
         {:ok, tasks} <- tasks(p["tasks"] || %{}),
         {:ok, agents} <- agents(p["agents"] || %{}),
         {:ok, slack} <- slack(p["slack"] || %{}),
         {:ok, people} <- people(p["people"] || %{}),
         {:ok, secrets} <- secrets(p["secrets"] || []) do
      {:ok,
       %{
         "repositories" => repos,
         "github" => github,
         "tasks" => tasks,
         "agents" => agents,
         "slack" => slack,
         "people" => people,
         "secrets" => secrets
       }}
    end
  end

  def permissions(_), do: {:error, "permissions is an object"}

  defp repositories(nil), do: {:ok, []}
  defp repositories("all"), do: {:ok, "all"}

  defp repositories(list) when is_list(list) do
    if Enum.all?(list, &(is_binary(&1) and Regex.match?(~r/^[\w.-]+\/[\w.-]+$/, &1))),
      do: {:ok, list |> Enum.uniq() |> Enum.sort()},
      else: {:error, "permissions.repositories is \"all\" or a list of owner/name"}
  end

  defp repositories(_),
    do: {:error, "permissions.repositories is \"all\" or a list of owner/name"}

  defp github(%{} = g) do
    Enum.reduce_while(g, {:ok, %{}}, fn {perm, level}, {:ok, acc} ->
      case @github_permissions[perm] do
        nil ->
          {:halt, {:error, "permissions.github: #{inspect(perm)} isn't available to extensions"}}

        levels ->
          if level in levels,
            do: {:cont, {:ok, Map.put(acc, perm, level)}},
            else:
              {:halt, {:error, "permissions.github.#{perm}: one of #{Enum.join(levels, ", ")}"}}
      end
    end)
  end

  defp github(_), do: {:error, "permissions.github is an object"}

  defp tasks(%{} = t) do
    with {:ok, max} <-
           bounded(t["max_concurrent"] || 1, 1, 50, "permissions.tasks.max_concurrent") do
      {:ok, %{"start" => t["start"] == true, "max_concurrent" => max}}
    end
  end

  defp tasks(_), do: {:error, "permissions.tasks is an object"}

  defp agents(%{} = a) do
    with {:ok, max} <-
           bounded(a["max_concurrent"] || 1, 1, 50, "permissions.agents.max_concurrent"),
         {:ok, per_day} <- bounded(a["per_day"] || 100, 1, 10_000, "permissions.agents.per_day") do
      {:ok, %{"run" => a["run"] == true, "max_concurrent" => max, "per_day" => per_day}}
    end
  end

  defp agents(_), do: {:error, "permissions.agents is an object"}

  defp slack(%{} = s) do
    with {:ok, post} <- channels(s["post"], "post"),
         {:ok, listen} <- channels(s["listen"], "listen"),
         {:ok, route} <- channels(s["route"], "route") do
      {:ok, %{"post" => post, "dm" => s["dm"] == true, "listen" => listen, "route" => route}}
    end
  end

  defp slack(_), do: {:error, "permissions.slack is an object"}

  defp channels(nil, _), do: {:ok, []}

  defp channels(list, what) when is_list(list) do
    if Enum.all?(list, &(is_binary(&1) and Regex.match?(~r/^[A-Z0-9]{6,20}$/, &1))),
      do: {:ok, list |> Enum.uniq() |> Enum.sort()},
      else: {:error, "permissions.slack.#{what} is a list of Slack channel ids"}
  end

  defp channels(_, what), do: {:error, "permissions.slack.#{what} is a list of Slack channel ids"}

  defp people(%{} = p), do: {:ok, %{"lookup" => p["lookup"] == true}}
  defp people(_), do: {:error, "permissions.people is an object"}

  defp secrets(list) when is_list(list) do
    each(list, fn
      %{"name" => name} = s when is_binary(name) ->
        hosts = s["hosts"] || []

        if Enum.all?(
             hosts,
             &(is_binary(&1) and Regex.match?(~r/^([a-z0-9-]+\.)+[a-z]{2,63}(:[0-9]{1,5})?$/, &1))
           ),
           do: {:ok, %{"name" => name, "hosts" => Enum.sort(Enum.uniq(hosts))}},
           else: {:error, "permissions.secrets: #{name}: hosts are host names"}

      _ ->
        {:error, "permissions.secrets: each has a name"}
    end)
  end

  defp secrets(_), do: {:error, "permissions.secrets is a list"}

  @doc """
  What `wanted` asks for beyond `granted`, as a list of `{area, detail}` in
  the vocabulary. Empty when it needs nothing new.
  """
  @spec new_permissions(map, map | nil) :: [{String.t(), String.t()}]
  def new_permissions(wanted, nil), do: describe(wanted)

  def new_permissions(wanted, granted), do: describe(wanted) -- describe(granted)

  @github_words %{
    "pull_requests" => "pull requests",
    "issues" => "issues",
    "contents" => "code",
    "checks" => "check runs",
    "statuses" => "commit statuses",
    "actions" => "Actions workflow runs",
    "metadata" => "repository metadata"
  }

  @doc """
  Every permission as `{area, detail}` lines, in the order owners read them,
  in the core's own words. Every surface that shows permissions shows these.
  `channel` names a Slack channel id; by default the id stays as it is.
  """
  @spec describe(map, (String.t() -> String.t())) :: [{String.t(), String.t()}]
  def describe(p, channel \\ & &1) do
    repos =
      case p["repositories"] do
        "all" -> [{"Repositories", "every connected repository"}]
        list -> Enum.map(list, &{"Repositories", &1})
      end

    github =
      for {perm, level} <- Enum.sort(p["github"]) do
        words = @github_words[perm]

        cond do
          perm == "merge" -> {"GitHub", "merge pull requests"}
          level == "write" -> {"GitHub", "read and change #{words}"}
          true -> {"GitHub", "read #{words}"}
        end
      end

    tasks =
      if p["tasks"]["start"],
        do: [{"Tasks", "start tasks, #{p["tasks"]["max_concurrent"]} at a time"}],
        else: []

    agents =
      if p["agents"]["run"],
        do: [
          {"Agents",
           "run short-lived agents, #{p["agents"]["max_concurrent"]} at a time, #{p["agents"]["per_day"]} a day"}
        ],
        else: []

    slack =
      Enum.map(p["slack"]["post"], &{"Slack", "post in #{channel.(&1)}"}) ++
        if(p["slack"]["dm"], do: [{"Slack", "message people directly"}], else: []) ++
        Enum.map(p["slack"]["listen"], &{"Slack", "read every message in #{channel.(&1)}"}) ++
        Enum.map(
          p["slack"]["route"],
          &{"Slack", "decide who answers messages in #{channel.(&1)}"}
        )

    people =
      if p["people"]["lookup"],
        do: [{"People", "look up members across Slack and GitHub"}],
        else: []

    secrets =
      for s <- p["secrets"] do
        hosts =
          if s["hosts"] == [],
            do: "connector verification only",
            else: "sent to #{Enum.join(s["hosts"], ", ")}"

        {"Secrets", "use #{s["name"]} (#{hosts})"}
      end

    repos ++ github ++ tasks ++ agents ++ slack ++ people ++ secrets
  end

  @doc "The Slack channel ids the permissions name."
  @spec channels(map | nil) :: [String.t()]
  def channels(%{"slack" => s}), do: Enum.uniq(s["post"] ++ s["listen"] ++ s["route"])
  def channels(_), do: []

  @doc """
  Everything an owner approves about a version, as `{area, detail}` lines:
  its permissions, the tools it offers agents (their descriptions are prompt
  text), its public connector endpoints, what people outside the
  organization can start, and how long it keeps idle workflow instances
  where it declares its own period.
  """
  @spec approval(map, (String.t() -> String.t())) :: [{String.t(), String.t()}]
  def approval(manifest, channel \\ & &1) do
    tools =
      for t <- manifest["tools"] || [],
          do:
            {"Tools", "offers its agents #{t["name"]}: #{String.slice(t["description"], 0, 200)}"}

    connectors =
      for c <- manifest["connectors"] || [],
          do:
            {"Connectors",
             "receives signed requests as #{c["name"]}, verified with #{c["secret"]}"}

    starters =
      for a <- manifest["workflow_instances"] || [],
          s <- a["subscriptions"],
          s["start"] and s["non_members"] do
        {"Non-members",
         "people outside the organization can start a #{a["type"]} with #{s["source"]} #{s["type"]}"}
      end

    retention =
      for a <- manifest["workflow_instances"] || [], days = a["idle_expiry_days"], days != nil do
        {"Retention", "keeps idle #{a["type"]} workflow instances for #{days_text(days)}"}
      end

    describe(manifest["permissions"], channel) ++ tools ++ connectors ++ starters ++ retention
  end

  defp days_text(1), do: "1 day"
  defp days_text(n), do: "#{n} days"

  @doc "What `wanted` (a manifest) asks an owner to approve beyond `granted` (one, or nil)."
  def new_approval(wanted, granted, channel \\ & &1)
  def new_approval(wanted, nil, channel), do: approval(wanted, channel)

  def new_approval(wanted, granted, channel),
    do: approval(wanted, channel) -- approval(granted, channel)

  @doc """
  Whether a version's needs are covered by an approved version's, so it may
  go live without a new approval (given a human merged it).
  """
  def covered?(wanted, granted), do: new_permissions(wanted, granted) == []

  defp each(list, fun) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, v} -> {:cont, {:ok, [v | acc]}}
        {:error, _} = e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      e -> e
    end
  end

  defp unique(list, what) do
    case list -- Enum.uniq(list) do
      [] -> :ok
      [dup | _] -> {:error, "#{what} #{inspect(dup)} is declared twice"}
    end
  end

  defp positive(n, _what) when is_integer(n) and n > 0, do: {:ok, n}
  defp positive(_, what), do: {:error, "#{what} is a positive integer"}

  defp bounded(n, lo, hi, _) when is_integer(n) and n >= lo and n <= hi, do: {:ok, n}
  defp bounded(_, lo, hi, what), do: {:error, "#{what} is an integer from #{lo} to #{hi}"}

  defp check(true, _), do: :ok
  defp check(_, message), do: {:error, message}

  defp prefixed(:ok, _), do: :ok
  defp prefixed({:error, m}, what), do: {:error, "#{what}: #{m}"}
end
