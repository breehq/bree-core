defmodule Bree.Activity do
  @moduledoc """
  What's happening in an organization, as it happens: Slack messages and
  replies, agents' runs and tool calls, tasks, build steps, the git gateway's
  decisions, and each sandbox's state on Substrate (created, running,
  suspended, resumed). Owners follow it with `bree activity` or the activity
  page; both start from `snapshot/1` and then take events from `subscribe/1`.

  Events are published where they happen and reach every node. A sandbox's
  state comes from Substrate, which has no change feed, so a watcher per
  organization lists its sandboxes a few times a second, but only while someone
  on that node is following.
  """

  import Ecto.Query
  alias Bree.Activity.Watcher
  alias Bree.{Agents, Repo}
  alias Bree.Agents.Agent

  @pubsub Bree.PubSub
  @window_hours 6

  def topic(org_id), do: "activity:" <> org_id

  @doc "Follows an organization's activity: events arrive as `{:activity, event}`."
  def subscribe(org_id) do
    Phoenix.PubSub.subscribe(@pubsub, topic(org_id))
    Watcher.watch(org_id, self())
  end

  @doc "Publishes an event, once the transaction it's part of commits."
  def publish(nil, _kind, _attrs), do: :ok

  def publish(org_id, kind, attrs) do
    event = event(kind, attrs)

    Repo.after_commit(fn ->
      Phoenix.PubSub.broadcast(@pubsub, topic(org_id), {:activity, event})
    end)
  end

  @doc false
  def publish_local(org_id, kind, attrs),
    do: Phoenix.PubSub.local_broadcast(@pubsub, topic(org_id), {:activity, event(kind, attrs)})

  defp event(kind, attrs) do
    attrs
    |> Map.new()
    |> Map.merge(%{
      id: Base.encode16(:crypto.strong_rand_bytes(6), case: :lower),
      kind: kind,
      node: node_name(node()),
      at: DateTime.utc_now() |> DateTime.truncate(:millisecond)
    })
  end

  defp node_name(node), do: node |> to_string() |> String.split("@") |> hd()

  @doc """
  The organization's recent state: its sandboxes and the workers they run on,
  its agents, tasks, builds and conversations of the last hours. A connected
  app's conversations are listed apart, by app, resource and audience, without
  what was said in them (ADR 0039).
  """
  def snapshot(org) do
    since = DateTime.add(DateTime.utc_now(), -@window_hours * 3600)
    naive = DateTime.to_naive(since)

    Repo.with_org(org.id, fn ->
      tasks =
        Repo.all(
          from t in Bree.Tasks.Task,
            left_join: r in Bree.Git.Repository,
            on: r.id == t.repository_id,
            where: t.updated_at > ^naive,
            order_by: [desc: t.inserted_at],
            limit: 30,
            select: %{
              id: t.id,
              title: t.title,
              status: t.status,
              agent_id: t.agent_id,
              build_id: t.build_id,
              conversation_id: t.conversation_id,
              repository: r.path,
              environment: t.environment,
              branch: t.branch,
              pull_request_url: t.pull_request_url,
              started_at: t.inserted_at
            }
        )

      builds =
        Repo.all(
          from b in Bree.Builds.Build,
            left_join: r in Bree.Git.Repository,
            on: r.id == b.repository_id,
            where: b.updated_at > ^naive,
            order_by: [desc: b.inserted_at],
            limit: 20,
            select: %{
              id: b.id,
              environment: b.environment,
              status: b.status,
              steps: b.steps,
              repository: r.path,
              task_id: b.task_id,
              warm_sandbox: b.warm_sandbox,
              error: b.error,
              started_at: b.inserted_at,
              finished_at: b.finished_at
            }
        )

      conversations =
        Repo.all(
          from c in Bree.Conversations.Conversation,
            where: c.updated_at > ^naive and is_nil(c.app_id) and is_nil(c.trial_id),
            order_by: [desc: c.updated_at],
            limit: 20,
            select: %{id: c.id, title: c.title}
        )

      app_conversations =
        Repo.all(
          from c in Bree.Conversations.Conversation,
            join: a in Bree.Apps.App,
            on: a.id == c.app_id,
            join: front in Agent,
            on: front.conversation_id == c.id and front.kind == "front",
            where: c.updated_at > ^naive and is_nil(c.trial_id),
            order_by: [desc: c.updated_at],
            limit: 20,
            select:
              {%{id: c.id, app: a.name, resource: c.app_resource, audience: c.app_audience},
               front.profile_version_id}
        )

      labels = Bree.Profiles.labels(Enum.map(app_conversations, &elem(&1, 1)))

      app_conversations =
        Enum.map(app_conversations, fn {c, version_id} ->
          Map.merge(c, Map.take(labels[version_id], [:profile, :version]))
        end)

      sandboxes = Watcher.sandboxes(org) || %{}

      live =
        for {name, %{state: s}} <- sandboxes, s in [:running, :resuming, :suspending], do: name

      agents =
        Repo.all(
          from a in Agent,
            where: a.updated_at > ^naive or a.sandbox_name in ^live,
            order_by: [desc: a.updated_at],
            limit: 40
        )

      runs = latest_runs(Enum.map(agents, & &1.id))

      run_labels =
        Bree.Profiles.labels(Enum.map(Map.values(runs), & &1.profile_version_id))

      task_by_agent = Map.new(tasks, &{&1.agent_id, &1})
      titles = Map.new(conversations, &{&1.id, &1.title})

      %{
        organization: %{slug: org.slug, name: org.name},
        nodes: Enum.map([node() | Node.list()], &node_name/1) |> Enum.sort(),
        node: node_name(node()),
        at: DateTime.utc_now() |> DateTime.truncate(:millisecond),
        workers: Watcher.workers(org),
        sandboxes: for({name, a} <- sandboxes, do: Map.put(a, :name, name)),
        agents:
          Enum.map(agents, fn a ->
            task = task_by_agent[a.id]
            run = runs[a.id]

            %{
              id: a.id,
              kind: a.kind,
              sandbox: a.sandbox_name,
              status: a.status,
              conversation_id: a.conversation_id,
              conversation: titles[a.conversation_id],
              task_id: task && task.id,
              task: task && task.title,
              run:
                run &&
                  Map.merge(
                    %{id: run.id, status: run.status, started_at: run.started_at},
                    Map.take(run_labels[run.profile_version_id], [:profile, :version])
                  )
            }
          end),
        tasks: tasks,
        builds: builds,
        conversations: conversations,
        app_conversations: app_conversations,
        extensions: Bree.Extensions.Feed.snapshot(org.id, since)
      }
    end)
  end

  defp latest_runs([]), do: %{}

  defp latest_runs(agent_ids) do
    Repo.all(
      from r in Agents.Run,
        where: r.agent_id in ^agent_ids,
        distinct: r.agent_id,
        order_by: [r.agent_id, desc: r.inserted_at]
    )
    |> Map.new(&{&1.agent_id, &1})
  end

  @doc """
  What an agent's ACP entry shows it doing, published at most once per kind
  of thing per run: a tool call by its title, or that it's thinking or writing.
  """
  def agent_entry(%Agent{} = agent, raw, run_id) do
    update = get_in(raw, ["message", "params", "update"]) || %{}

    case update do
      # Harnesses first name a shell call "Terminal", then by its command.
      %{"sessionUpdate" => u, "title" => title, "toolCallId" => id}
      when u in ["tool_call", "tool_call_update"] and is_binary(title) and
             title not in ["", "Terminal"] ->
        title = shown(agent, title)

        once({agent.id, :tool, id, title}, fn ->
          publish(agent.org_id, "agent.tool", %{
            agent_id: agent.id,
            sandbox: agent.sandbox_name,
            run_id: run_id,
            title: String.slice(title, 0, 160),
            tool: tool_name(title)
          })
        end)

      %{"sessionUpdate" => "agent_thought_chunk"} ->
        once({agent.id, :thinking, run_id}, fn ->
          publish(agent.org_id, "agent.thinking", %{
            agent_id: agent.id,
            sandbox: agent.sandbox_name
          })
        end)

      %{"sessionUpdate" => "agent_message_chunk"} ->
        once({agent.id, :writing, run_id}, fn ->
          publish(agent.org_id, "agent.writing", %{
            agent_id: agent.id,
            sandbox: agent.sandbox_name
          })
        end)

      _ ->
        :ok
    end
  end

  # Bree's own tools appear to the harness as `bree: <tool>`.
  defp tool_name("bree: " <> tool), do: "bree:" <> tool
  defp tool_name(_), do: nil

  # Entries are stored by the agent's server, one process per agent, so its dictionary remembers.
  defp once(key, fun) do
    seen = Process.get(:activity_seen, MapSet.new())

    unless MapSet.member?(seen, key) do
      Process.put(:activity_seen, MapSet.put(trim(seen), key))
      fun.()
    end

    :ok
  end

  defp shown(%Agent{app_id: nil}, title), do: title

  defp shown(_app_agent, title) do
    case Regex.run(~r/^(?:bree: |mcp__bree__)([A-Za-z0-9_.-]{1,128})$/, title) do
      [_, name] -> "bree: " <> name
      nil -> "a tool"
    end
  end

  defp trim(seen), do: if(MapSet.size(seen) > 500, do: MapSet.new(), else: seen)
end
