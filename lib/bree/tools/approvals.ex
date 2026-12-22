defmodule Bree.Tools.Approvals do
  @moduledoc """
  Tool calls a rule says to ask about (ADR 0018), as approvals of kind
  `tool_call` (ADR 0035). The call waits while a person decides, up to the
  rule's timeout (ten minutes by default); nobody deciding counts as a
  decline, and the agent is told either way in the call's result.

  The person the agent acts for decides, unless the rule names `owners`, or
  the agent acts for nobody. They may approve the call once, or for the rest
  of the agent's session: later calls of the same tool by the same agent
  then go ahead without asking, while the policy still says `ask`.

  A retry of the same call (same agent, person, tool and arguments) while
  its approval is pending, or within a few minutes of its decision, attaches
  to that approval instead of asking again: it waits on the same decision,
  gets the same decline, or gets the result of the one run. Asking takes a
  database lock on the call's key, and the approved call is claimed in the
  database before it runs, so this holds across core nodes.

  In a connected app's conversation (ADR 0039) only the person the agent acts
  for decides, in the app: nothing goes to Slack, and an approval for the
  session covers only the person who gave it.

  Config (`:bree, Bree.Tools.Approvals`): `run_wait_ms` (5 minutes), how long
  a retry waits for the run another caller claimed.
  """
  @behaviour Bree.Approvals.Kind

  import Ecto.Query
  require Logger
  alias Bree.{Approvals, Audit, Repo}
  alias Bree.Accounts.Principal
  alias Bree.Approvals.Approval
  alias Bree.Tools.{Ask, Context}

  @max_shown 2_000
  @retry_window_s 300
  @lock_namespace 30_035

  @doc """
  How long a harness should wait for one call of Bree's tools: the longest
  an approval can wait, then time for the call to run.
  """
  def longest_call_s, do: Bree.Tools.Policy.max_timeout() + 600

  @doc """
  Asks for the call, or attaches to the same call's approval, and waits for
  the decision: `{:ok, approval, how}` to go ahead, or
  `{:error, message_for_the_agent, approval, how}`. `how` is `:asked`,
  `:joined` or `:grant` (approved for the session, which runs every call);
  an asked or joined call runs through `run_once/2`.
  """
  def ask(%Context{} = ctx, %{name: name} = spec, args, decision) do
    case attach_or_create(ctx, spec, args, decision) do
      {:grant, grant} ->
        {:ok, grant, :grant}

      {how, approval} ->
        case Approvals.await(approval) do
          %Approval{status: "approved"} = a ->
            {:ok, a, how}

          %Approval{status: "declined"} = a ->
            by = Repo.with_org(a.org_id, fn -> Repo.get(Principal, a.decided_by_id) end)

            {:error,
             "#{(by && by.name) || "Someone"} declined your call of #{name}, so it didn't run. " <>
               "Carry on without it, or say in your reply what you couldn't do.", a, how}

          %Approval{status: "expired"} = a ->
            timeout = a.details["timeout_seconds"] || decision.timeout_seconds

            {:error,
             "Nobody approved your call of #{name} within #{minutes(timeout)}, " <>
               "so it was declined and didn't run. Carry on without it, or say in your reply what you're waiting for.",
             a, how}

          %Approval{} = a ->
            {:error, "Your call of #{name} didn't run: its approval is #{a.status}.", a, how}
        end
    end
  end

  defp minutes(s) when s < 120, do: "#{s} seconds"
  defp minutes(s), do: "#{div(s, 60)} minutes"

  defp attach_or_create(%Context{org: org} = ctx, spec, args, decision) do
    key = call_key(ctx, spec.name, args)

    Repo.with_org(org.id, fn ->
      {:ok, found} =
        Repo.transact(fn ->
          Repo.query!("SELECT pg_advisory_xact_lock($1, hashtext($2))", [@lock_namespace, key])

          case joinable(ctx, key) do
            %Approval{} = a ->
              joined!(ctx, a)
              {:ok, {:joined, a}}

            nil ->
              case session_grant(ctx, spec.name) do
                %Approval{} = grant -> {:ok, {:grant, grant}}
                nil -> {:ok, {:asked, create(ctx, spec, args, decision, key)}}
              end
          end
        end)

      found
    end)
  end

  @doc """
  The call's identity: the agent, the person it acts for, the tool and its
  arguments as canonical JSON (object keys sorted), hashed.
  """
  def call_key(%Context{agent: agent, principal: principal}, name, args) do
    [agent.id, (principal && principal.id) || "", name, Jason.encode!(canonical(args))]
    |> Enum.join("\n")
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp canonical(map) when is_map(map) and not is_struct(map) do
    map
    |> Enum.map(fn {k, v} -> {to_string(k), canonical(v)} end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Jason.OrderedObject.new()
  end

  defp canonical(list) when is_list(list), do: Enum.map(list, &canonical/1)
  defp canonical(other), do: other

  defp joinable(ctx, key) do
    now = DateTime.utc_now()
    since = DateTime.add(now, -@retry_window_s)

    Repo.one(
      from a in Approval,
        join: t in Ask,
        on: t.id == a.id,
        where:
          a.agent_id == ^ctx.agent.id and a.kind == "tool_call" and t.call_key == ^key and
            ((a.status == "pending" and a.expires_at > ^now) or
               (a.status in ["approved", "declined"] and a.decided_at > ^since)),
        order_by: [desc: a.inserted_at],
        limit: 1
    )
  end

  defp joined!(%Context{agent: agent, org: org, principal: principal}, a) do
    Audit.record!(org.id, "tool.approval_joined",
      agent_id: agent.id,
      principal_id: principal && principal.id,
      subject: a,
      data: %{tool: a.details["tool"], server: a.details["server"], status: a.status}
    )

    Logger.info("tool call joined its approval",
      org_id: org.id,
      agent_id: agent.id,
      task_id: a.task_id,
      approval_id: a.id,
      tool: a.details["tool"],
      status: a.status
    )
  end

  defp session_grant(ctx, name) do
    from(a in Approval,
      where:
        a.agent_id == ^ctx.agent.id and a.kind == "tool_call" and a.status == "approved" and
          a.decision == "session" and fragment("?->>'tool'", a.details) == ^name,
      limit: 1
    )
    |> granted_to(ctx)
    |> Repo.one()
  end

  defp granted_to(query, %Context{agent: %{app_id: nil}}), do: query

  defp granted_to(query, %Context{principal: %Principal{id: id}}),
    do: where(query, [a], a.principal_id == ^id and a.decided_by_id == ^id)

  defp asked_from(%{app_id: nil} = agent, task, facts),
    do: %{
      "agent_kind" => agent.kind,
      "repository" => facts.repository,
      "environment" => facts.environment,
      "surface" => facts.surface,
      "task" =>
        task &&
          %{
            "id" => task.id,
            "title" => task.title,
            "intent" => String.slice(task.intent, 0, 1500)
          },
      "recent" => Bree.Tasks.recent_lines(agent.id, 12)
    }

  defp asked_from(agent, _task, facts),
    do: %{"agent_kind" => agent.kind, "surface" => facts.surface}

  defp create(
         %Context{agent: agent, org: org, principal: principal} = ctx,
         spec,
         args,
         decision,
         key
       ) do
    deciders =
      case {decision.approvers, principal} do
        {"person", %Principal{kind: "human"}} -> "person"
        _ -> "owners"
      end

    task = Repo.get_by(Bree.Tasks.Task, agent_id: agent.id)
    facts = Bree.Tools.Policy.facts(ctx)
    server = server(spec.name)
    id = UUIDv7.generate()

    a =
      Approvals.create!(
        %{
          id: id,
          org_id: org.id,
          kind: "tool_call",
          title: "Call #{spec.name}",
          summary: shown(spec.description),
          details: %{
            "tool" => spec.name,
            "server" => server,
            "arguments" => shown_args(args),
            "rule_id" => decision.rule && decision.rule.id,
            "timeout_seconds" => decision.timeout_seconds
          },
          context: asked_from(agent, task, facts),
          agent_id: agent.id,
          task_id: task && task.id,
          conversation_id: agent.conversation_id || (task && task.conversation_id),
          principal_id: principal && principal.id,
          deciders: deciders,
          expires_at: DateTime.add(DateTime.utc_now(), decision.timeout_seconds)
        },
        ask: agent.app_id == nil
      )

    Repo.insert!(%Ask{id: id, org_id: org.id, call_key: key})

    Audit.record!(org.id, "tool.approval_requested",
      agent_id: agent.id,
      principal_id: principal && principal.id,
      subject: a,
      data: %{tool: spec.name, server: server, deciders: deciders}
    )

    a
  end

  ## Running once

  @doc """
  Runs an approved call's `fun` once for its approval, whichever caller
  claims it first. Returns `{result, true}` to the caller that ran it, and
  `{result, false}` to the others, who get the stored result.
  """
  def run_once(%Approval{id: id, org_id: org_id} = a, fun) do
    Phoenix.PubSub.subscribe(Bree.PubSub, run_topic(id))

    try do
      if claim(org_id, id) do
        result = fun.()
        finish(org_id, id, result)
        {result, true}
      else
        deadline = System.monotonic_time(:millisecond) + config(:run_wait_ms, 300_000)
        {await_run(a, deadline), false}
      end
    after
      Phoenix.PubSub.unsubscribe(Bree.PubSub, run_topic(id))
    end
  end

  defp run_topic(id), do: "tool_call_run:" <> id

  defp claim(org_id, id) do
    now = DateTime.utc_now()

    {n, _} =
      Repo.with_org(org_id, fn ->
        Repo.update_all(
          from(t in Ask, where: t.id == ^id and is_nil(t.run_status)),
          set: [run_status: "running", started_at: now, updated_at: now]
        )
      end)

    n == 1
  end

  defp finish(org_id, id, result) do
    now = DateTime.utc_now()

    Repo.with_org(org_id, fn ->
      Repo.update_all(
        from(t in Ask, where: t.id == ^id),
        set: [
          run_status: "done",
          result: :erlang.term_to_binary(result, [:compressed]),
          finished_at: now,
          updated_at: now
        ]
      )
    end)

    Phoenix.PubSub.broadcast(Bree.PubSub, run_topic(id), {:tool_call_ran, id})
  end

  defp await_run(%Approval{id: id, org_id: org_id} = a, deadline) do
    case Repo.with_org(org_id, fn -> Repo.get(Ask, id) end) do
      %Ask{run_status: "done", result: bin} when is_binary(bin) ->
        :erlang.binary_to_term(bin, [:safe])

      %Ask{run_status: "done"} ->
        {:error,
         "Your call of #{a.details["tool"]} already ran once for this approval, and its result is no longer kept."}

      _ ->
        left = deadline - System.monotonic_time(:millisecond)

        if left <= 0 do
          {:error,
           "Your call of #{a.details["tool"]} was approved and an identical earlier call is running it, " <>
             "but its result didn't arrive in time. Check whether it took effect before calling it again."}
        else
          receive do
            {:tool_call_ran, ^id} -> await_run(a, deadline)
          after
            min(left, Approvals.poll_ms()) -> await_run(a, deadline)
          end
        end
    end
  end

  @doc "Drops results kept for retries once no retry can attach. Run by the sweep."
  def forget_results do
    since = DateTime.add(DateTime.utc_now(), -2 * @retry_window_s)

    Repo.system(fn ->
      Repo.update_all(
        from(t in Ask, where: not is_nil(t.result) and t.finished_at < ^since),
        set: [result: nil]
      )
    end)

    :ok
  end

  defp server(name) do
    case String.split(name, "__", parts: 2) do
      [s, _] -> s
      _ -> nil
    end
  end

  defp shown(text) when is_binary(text), do: String.slice(text, 0, @max_shown)
  defp shown(_), do: ""

  defp shown_args(args) do
    json = Jason.encode!(args, pretty: true)

    if byte_size(json) > @max_shown,
      do: %{"truncated" => String.slice(json, 0, @max_shown)},
      else: args
  end

  ## The approval kind

  @impl true
  def options(a, p), do: if(decider?(a, p), do: ["once", "session"], else: [])

  @impl true
  def may_decline?(a, p), do: decider?(a, p)

  defp decider?(%Approval{deciders: "person", principal_id: id}, %Principal{id: id, kind: "human"}),
       do: true

  defp decider?(%Approval{deciders: "owners"}, %Principal{role: "owner", kind: "human"}),
    do: true

  defp decider?(_a, _p), do: false

  @impl true
  def decide(%Bree.Scope{principal: principal}, a, decision) do
    if decider?(a, principal) do
      {status, option} =
        case decision do
          {:approve, o} -> {"approved", o}
          :decline -> {"declined", nil}
        end

      a = Approvals.close!(a, status, option, principal)

      Audit.record!(a.org_id, "tool." <> status,
        agent_id: a.agent_id,
        principal_id: principal.id,
        subject: a,
        data: %{tool: a.details["tool"], server: a.details["server"], decision: option}
      )

      {:ok, a}
    else
      {:error,
       {:forbidden,
        if(a.deciders == "owners",
          do: "only an owner can decide this",
          else: "only the person the agent is working for can decide this"
        )}}
    end
  end

  @impl true
  def expired(a) do
    Audit.record!(a.org_id, "tool.approval_expired",
      agent_id: a.agent_id,
      principal_id: a.principal_id,
      subject: a,
      outcome: "error",
      data: %{tool: a.details["tool"], server: a.details["server"]}
    )

    :ok
  end

  defp config(key, default),
    do: Application.get_env(:bree, __MODULE__, []) |> Keyword.get(key, default)

  @impl true
  def recipients(%Approval{deciders: "person", principal_id: id}) when is_binary(id),
    do: [Repo.get!(Principal, id)]

  def recipients(%Approval{org_id: org_id}),
    do:
      Repo.all(
        from p in Principal,
          where: p.org_id == ^org_id and p.role == "owner" and p.kind == "human",
          order_by: p.handle
      )

  @impl true
  def prompt(%Approval{} = a) do
    esc = &Approvals.Slack.esc/1
    ctx = a.context || %{}
    for_ = a.principal_id && Repo.get(Principal, a.principal_id)
    who = if for_, do: "#{esc.(for_.name)}'s #{ctx["agent_kind"]} agent", else: "An agent"

    where =
      case ctx do
        %{"task" => %{"title" => t}, "repository" => r} when is_binary(r) ->
          " on the task “#{esc.(t)}” in #{esc.(r)}"

        %{"repository" => r} when is_binary(r) ->
          " in #{esc.(r)}"

        _ ->
          ""
      end

    from =
      case a.details["server"] do
        nil -> ""
        s -> " from the #{esc.(s)} MCP server"
      end

    args =
      a.details["arguments"]
      |> Jason.encode!(pretty: true)
      |> esc.()
      |> String.replace("```", "'''")

    "*#{who} wants to call `#{esc.(a.details["tool"])}`*#{from}#{where}.\n" <>
      if(a.summary != "", do: "*The tool:* #{esc.(String.slice(a.summary, 0, 300))}\n", else: "") <>
      "*Arguments:*\n```#{args}```" <>
      Approvals.Slack.recent(a) <>
      "\nThe call waits until #{Calendar.strftime(a.expires_at, "%H:%M UTC")}; no answer declines it."
  end

  @impl true
  def option_label("once"), do: "Approve once"
  def option_label("session"), do: "Allow for this session"

  @impl true
  def click_reply(_a, {:ok, %Approval{status: "approved", decision: "session"}}),
    do: "Approved for the rest of this agent's session. The call goes ahead."

  def click_reply(_a, {:ok, %Approval{status: "approved"}}), do: "Approved. The call goes ahead."
  def click_reply(_a, {:ok, %Approval{status: "declined"}}), do: "Declined. The agent is told."
  def click_reply(_a, other), do: Approvals.Slack.click_reply(other)
end
