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
  """
  @behaviour Bree.Approvals.Kind

  import Ecto.Query
  require Logger
  alias Bree.{Approvals, Audit, Repo}
  alias Bree.Accounts.Principal
  alias Bree.Approvals.Approval
  alias Bree.Tools.Context

  @max_shown 2_000

  @doc """
  Asks for the call and waits for the decision: `{:ok, approval}` to go
  ahead, or `{:error, message_for_the_agent, approval}`.
  """
  def ask(%Context{} = ctx, %{name: name} = spec, args, decision) do
    case session_grant(ctx, name) do
      %Approval{} = grant ->
        {:ok, grant}

      nil ->
        approval = create(ctx, spec, args, decision)

        case Approvals.await(approval) do
          %Approval{status: "approved"} = a ->
            {:ok, a}

          %Approval{status: "declined"} = a ->
            by = Repo.with_org(a.org_id, fn -> Repo.get(Principal, a.decided_by_id) end)

            {:error,
             "#{(by && by.name) || "Someone"} declined your call of #{name}, so it didn't run. " <>
               "Carry on without it, or say in your reply what you couldn't do.", a}

          %Approval{status: "expired"} = a ->
            {:error,
             "Nobody approved your call of #{name} within #{minutes(decision.timeout_seconds)}, " <>
               "so it was declined and didn't run. Carry on without it, or say in your reply what you're waiting for.",
             a}

          %Approval{} = a ->
            {:error, "Your call of #{name} didn't run: its approval is #{a.status}.", a}
        end
    end
  end

  defp minutes(s) when s < 120, do: "#{s} seconds"
  defp minutes(s), do: "#{div(s, 60)} minutes"

  defp session_grant(ctx, name) do
    Repo.with_org(ctx.org.id, fn ->
      Repo.one(
        from a in Approval,
          where:
            a.agent_id == ^ctx.agent.id and a.kind == "tool_call" and a.status == "approved" and
              a.decision == "session" and fragment("?->>'tool'", a.details) == ^name,
          limit: 1
      )
    end)
  end

  defp create(%Context{agent: agent, org: org, principal: principal} = ctx, spec, args, decision) do
    deciders =
      case {decision.approvers, principal} do
        {"person", %Principal{kind: "human"}} -> "person"
        _ -> "owners"
      end

    task = Repo.with_org(org.id, fn -> Repo.get_by(Bree.Tasks.Task, agent_id: agent.id) end)
    facts = Bree.Tools.Policy.facts(ctx)
    server = server(spec.name)

    Repo.with_org(org.id, fn ->
      {:ok, approval} =
        Repo.transact(fn ->
          a =
            Approvals.create!(%{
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
              context: %{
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
              },
              agent_id: agent.id,
              task_id: task && task.id,
              conversation_id: agent.conversation_id || (task && task.conversation_id),
              principal_id: principal && principal.id,
              deciders: deciders,
              expires_at: DateTime.add(DateTime.utc_now(), decision.timeout_seconds)
            })

          Audit.record!(org.id, "tool.approval_requested",
            agent_id: agent.id,
            principal_id: principal && principal.id,
            subject: a,
            data: %{tool: spec.name, server: server, deciders: deciders}
          )

          {:ok, a}
        end)

      approval
    end)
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
