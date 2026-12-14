defmodule Bree.Network.Requests do
  @moduledoc """
  Agents asking a person for network access (ADR 0033), as approvals of kind
  `network_access` (ADR 0035). Off unless an owner turns it on, for the kinds
  of agent and the repositories they choose.

  An agent's request names hosts, ports, a mode and its reason. It goes to the
  organization's owners and, when every host is within the member ceiling, to
  the person the agent acts for. They see the hosts, the reason, the task and
  what the agent was doing. Whoever decides chooses the scope:

    * `task`: this agent, for as long as its task is open, across freezes and
      resumes, until it's cancelled;
    * `baseline`: a new baseline rule for this kind of agent in this
      repository. Owners only.

  `*` and wildcards over a single label need an owner. A request nobody
  decides expires. Either way the agent is told, and nothing opens until a
  person says so. Each agent may have a few requests pending and make a few
  an hour.

  Config (`:bree, Bree.Network.Requests`): `timeout_minutes` (30),
  `max_pending` (3), `max_per_hour` (5).
  """
  @behaviour Bree.Approvals.Kind

  import Ecto.Query
  require Logger
  alias Bree.{Agents, Approvals, Audit, Network, Repo, Scope}
  alias Bree.Accounts.Principal
  alias Bree.Agents.Agent
  alias Bree.Approvals.Approval
  alias Bree.Network.{Allow, Host, Policy, Request, Rule}
  alias Bree.Tools.Context

  @doc "Whether agents of `kind` working in `repo` (or none) may ask for access."
  def enabled_for?(org_id, kind, repo) do
    s = Network.settings(org_id)

    s.requests_enabled and kind in s.request_kinds and
      (s.request_repositories == [] or (repo != nil and repo.path in s.request_repositories))
  end

  ## Asking

  @doc """
  Records the calling agent's request and asks the people who may decide.
  Returns the text the agent is told.
  """
  def create(%Context{agent: agent, org: org, principal: principal, repository: repo}, args) do
    Repo.with_org(org.id, fn ->
      with :ok <- enabled(org.id, agent, repo),
           %Principal{} <-
             principal ||
               {:error, "nobody is directing your work right now, so there's no one to ask"},
           {:ok, allow} <- allow(args),
           {:ok, reason} <- reason(args["reason"]),
           :ok <- not_allowed_yet(agent, repo, allow),
           nil <- pending_same(agent, allow),
           :ok <- within_limits(agent) do
        insert(org, agent, principal, repo, allow, reason)
      else
        %Request{} = r ->
          r = load(r)

          {:ok, "You already asked for #{hosts_text(r)}; it's waiting for #{approvers_text(r)}."}

        error ->
          error
      end
    end)
  end

  defp enabled(org_id, agent, repo) do
    if enabled_for?(org_id, agent.kind, repo),
      do: :ok,
      else: {:error, "the organization doesn't let agents ask for network access here"}
  end

  defp allow(args) do
    case Allow.normalize(Map.take(args, ["hosts", "ports", "mode"]),
           star: :checked_later,
           where: "the request"
         ) do
      {:ok, a} ->
        a = Map.update!(a, "hosts", &Enum.sort/1)

        if length(a["hosts"]) > 16,
          do: {:error, "ask for at most 16 hosts at once"},
          else: {:ok, a}

      e ->
        e
    end
  end

  defp reason(r) when is_binary(r) do
    r = String.trim(r)

    cond do
      r == "" -> {:error, "say why you need it: the people deciding read your reason"}
      String.length(r) > 2000 -> {:error, "keep the reason under 2000 characters"}
      true -> {:ok, r}
    end
  end

  defp reason(_), do: {:error, "say why you need it: the people deciding read your reason"}

  defp not_allowed_yet(agent, repo, allow) do
    case Bree.Agents.Provisioner.policy(agent, repo, strict: false) do
      {:ok, _kind, composed} ->
        if Enum.all?(pairs(allow), fn {h, p} -> Policy.allows?(composed.entries, h, p) end),
          do:
            {:error,
             "#{Enum.join(allow["hosts"], ", ")} on port #{Enum.join(allow["ports"], ", ")} is already allowed; network_policy shows how. If it still fails, the cause is elsewhere"},
          else: :ok

      {:error, _} ->
        :ok
    end
  end

  defp pairs(a), do: for(h <- a["hosts"], p <- a["ports"], do: {h, p})

  defp within_limits(agent) do
    hour_ago = DateTime.add(DateTime.utc_now(), -3600)

    {pending, recent} =
      Repo.one(
        from a in Approval,
          where: a.agent_id == ^agent.id and a.kind == "network_access",
          select:
            {filter(count(a.id), a.status == "pending"),
             filter(count(a.id), a.inserted_at > ^hour_ago)}
      )

    cond do
      pending >= config(:max_pending, 3) ->
        {:error,
         "you have #{pending} requests waiting already; wait for a decision before asking again"}

      recent >= config(:max_per_hour, 5) ->
        {:error,
         "you've asked #{recent} times in the last hour, the most allowed; carry on without it or ask later"}

      true ->
        :ok
    end
  end

  defp pending_same(agent, a) do
    Repo.one(
      from r in Request,
        join: ap in Approval,
        on: ap.id == r.id,
        where:
          ap.agent_id == ^agent.id and ap.status == "pending" and r.hosts == ^a["hosts"] and
            r.ports == ^a["ports"] and r.mode == ^a["mode"],
        limit: 1
    )
  end

  defp insert(org, agent, principal, repo, allow, reason) do
    task = Repo.get_by(Bree.Tasks.Task, agent_id: agent.id)
    timeout = config(:timeout_minutes, 30)
    id = UUIDv7.generate()

    request = %Request{
      id: id,
      org_id: org.id,
      hosts: allow["hosts"],
      ports: allow["ports"],
      mode: allow["mode"],
      reason: reason
    }

    member? = member_may_approve?(org.id, request)

    {:ok, request} =
      Repo.transact(fn ->
        approval =
          Approvals.create!(%{
            id: id,
            org_id: org.id,
            kind: "network_access",
            title: "Network access to " <> Enum.join(request.hosts, ", "),
            summary: reason,
            details: %{"hosts" => request.hosts, "ports" => request.ports, "mode" => request.mode},
            context: context(agent, task, repo),
            agent_id: agent.id,
            task_id: task && task.id,
            conversation_id: agent.conversation_id || (task && task.conversation_id),
            principal_id: principal.id,
            deciders: if(member?, do: "person_or_owners", else: "owners"),
            expires_at: DateTime.add(DateTime.utc_now(), timeout * 60)
          })

        request = %{Repo.insert!(request) | approval: approval}

        Audit.record!(org.id, "network.requested",
          principal_id: principal.id,
          agent_id: agent.id,
          subject: request,
          data: %{hosts: request.hosts, ports: request.ports, mode: request.mode, reason: reason}
        )

        {:ok, request}
      end)

    Bree.Activity.publish(org.id, "network.requested", %{
      request_id: request.id,
      agent_id: agent.id,
      task_id: task && task.id,
      hosts: request.hosts,
      ports: request.ports,
      mode: request.mode,
      reason: reason,
      for: principal.name,
      member_may_approve: member?
    })

    Logger.info("network access requested",
      org_id: org.id,
      agent_id: agent.id,
      task_id: task && task.id,
      request_id: request.id,
      hosts: request.hosts
    )

    {:ok,
     "Asked #{approvers_text(request)} for #{hosts_text(request)} (request #{request.id}). " <>
       "Nothing opens until someone approves. You'll get a message with the decision, " <>
       "or when the request expires in #{timeout} minutes. Carry on with what you can, or end your turn and say what you're waiting for."}
  end

  defp context(agent, task, repo) do
    %{
      "agent_kind" => agent.kind,
      "repository" => repo && repo.path,
      "task" =>
        task &&
          %{
            "id" => task.id,
            "title" => task.title,
            "intent" => String.slice(task.intent, 0, 1500)
          },
      "recent" => Bree.Tasks.recent_lines(agent.id, 12)
    }
  end

  defp hosts_text(r) do
    "#{Enum.join(r.hosts, ", ")} (#{r.mode}, port #{Enum.join(r.ports, ", ")})"
  end

  defp approvers_text(r) do
    if member_may_approve?(r.org_id, r),
      do: "the person you're working for or an owner",
      else: "the organization's owners"
  end

  @doc """
  Whether the person the agent acts for may approve the request: every host is
  within the member ceiling and none is `*` or a wildcard over one label.
  """
  def member_may_approve?(org_id, %{hosts: hosts}) do
    ceiling = Network.settings(org_id).member_ceiling
    Enum.all?(hosts, &(Host.covered?(ceiling, &1) and not Host.broad?(&1)))
  end

  def member_may_approve?(org_id, %Approval{details: %{"hosts" => hosts}}),
    do: member_may_approve?(org_id, %{hosts: hosts})

  ## Deciding

  @doc """
  Approves a pending request, for `task` (default) or the `baseline`. Owners
  may approve anything; the person the agent acts for, a request within the
  member ceiling, for its task.
  """
  def approve(%Scope{} = scope, id, decision \\ "task") do
    result(Approvals.decide(scope, id, {:approve, decision || "task"}))
  end

  @doc "Declines a pending request, for an owner or the person the agent acts for."
  def decline(%Scope{} = scope, id), do: result(Approvals.decide(scope, id, :decline))

  defp result({:ok, %Approval{kind: "network_access"} = a}), do: {:ok, load(a)}
  defp result({:ok, %Approval{}}), do: {:error, :not_found}
  defp result(error), do: error

  @impl true
  def options(%Approval{}, %Principal{role: "owner", kind: "human"}), do: ["task", "baseline"]

  def options(%Approval{principal_id: id} = a, %Principal{id: id, kind: "human"}) do
    if member_may_approve?(a.org_id, a), do: ["task"], else: []
  end

  def options(_a, _p), do: []

  @impl true
  def may_decline?(_a, %Principal{role: "owner", kind: "human"}), do: true
  def may_decline?(%Approval{principal_id: id}, %Principal{id: id, kind: "human"}), do: true
  def may_decline?(_a, _p), do: false

  @impl true
  def decide(%Scope{org: org, principal: principal}, %Approval{} = a, decision) do
    with :ok <- not_ended(a),
         :ok <- may_decide(org.id, principal, a, decision) do
      apply_decision(org, principal, load(a), decision)
    end
  end

  defp not_ended(a), do: if(task_ended?(a), do: {:error, {:not_pending, "ended"}}, else: :ok)

  defp task_ended?(%Approval{task_id: nil}), do: false

  defp task_ended?(%Approval{task_id: id}),
    do: Repo.one(from t in Bree.Tasks.Task, where: t.id == ^id, select: t.status) == "cancelled"

  defp may_decide(_org_id, %Principal{role: "owner"}, _a, _decision), do: :ok

  defp may_decide(_org_id, _p, _a, {:approve, "baseline"}),
    do: {:error, {:forbidden, "only an owner can add to the organization's baseline"}}

  defp may_decide(org_id, %Principal{id: id}, %Approval{principal_id: id} = a, decision) do
    cond do
      decision == :decline ->
        :ok

      member_may_approve?(org_id, a) ->
        :ok

      true ->
        {:error,
         {:forbidden,
          "#{Enum.join(a.details["hosts"], ", ")} is beyond what members may approve; an owner decides"}}
    end
  end

  defp may_decide(_org_id, _p, _a, _decision),
    do:
      {:error,
       {:forbidden, "only an owner, or the person the agent is working for, can decide this"}}

  defp apply_decision(org, principal, request, {:approve, scope}) do
    agent = Repo.get!(Agent, request.approval.agent_id)
    rule = if scope == "baseline", do: add_to_baseline(org, principal, agent, request)

    request =
      if rule,
        do: request |> Ecto.Changeset.change(rule_id: rule.id) |> Repo.update!(),
        else: request

    approval = Approvals.close!(request.approval, "approved", scope, principal)
    request = %{request | approval: approval}
    decided(org, principal, request, agent, "approved")

    if scope == "task",
      do: Repo.after_commit(fn -> Agents.refresh_agent_egress(agent) end)

    tell(
      agent,
      request,
      "#{principal.name} approved #{hosts_text(request)}" <>
        if(scope == "task",
          do: " for this task.",
          else: " for every #{agent.kind} agent#{where_text(request)}."
        ) <>
        " It takes effect within about five seconds."
    )

    {:ok, approval}
  end

  defp apply_decision(org, principal, request, :decline) do
    agent = Repo.get!(Agent, request.approval.agent_id)
    approval = Approvals.close!(request.approval, "declined", nil, principal)
    request = %{request | approval: approval}
    decided(org, principal, request, agent, "declined")

    tell(
      agent,
      request,
      "#{principal.name} declined #{hosts_text(request)}. Those hosts stay closed: carry on without them, " <>
        "or explain in your summary what you couldn't do and why."
    )

    {:ok, approval}
  end

  defp where_text(%Request{approval: %{context: %{"repository" => repo}}}) when is_binary(repo),
    do: " in #{repo}"

  defp where_text(_), do: ""

  defp add_to_baseline(org, principal, agent, request) do
    repos = if r = request.approval.context["repository"], do: [r], else: []

    {:ok, %Rule{} = rule} =
      Network.add_rule(Scope.new(org, principal), %{
        "hosts" => request.hosts,
        "ports" => request.ports,
        "mode" => request.mode,
        "kinds" => [agent.kind],
        "repositories" => repos,
        "open" => "*" in request.hosts
      })

    rule
  end

  defp decided(org, principal, request, agent, outcome) do
    a = request.approval

    Audit.record!(org.id, "network." <> outcome,
      principal_id: principal && principal.id,
      agent_id: agent.id,
      subject: request,
      data: %{
        hosts: request.hosts,
        ports: request.ports,
        mode: request.mode,
        scope: a.decision
      }
    )

    Bree.Activity.publish(org.id, "network.decided", %{
      request_id: request.id,
      agent_id: agent.id,
      task_id: a.task_id,
      hosts: request.hosts,
      outcome: outcome,
      scope: a.decision,
      by: principal && principal.name
    })

    Logger.info("network request #{outcome}",
      org_id: org.id,
      agent_id: agent.id,
      task_id: a.task_id,
      request_id: request.id,
      principal_id: principal && principal.id,
      scope: a.decision
    )
  end

  # Told as the person the agent was acting for when it asked, once the decision is committed.
  defp tell(agent, request, body) do
    Repo.after_commit(fn ->
      Repo.with_org(agent.org_id, fn ->
        sender = Repo.get!(Principal, request.approval.principal_id)

        {:ok, _} =
          Agents.send_message(agent, sender, body, "core", key: "network-request:" <> request.id)
      end)
    end)
  end

  ## Endings

  @impl true
  def expired(%Approval{} = a) do
    request = load(a)
    org = Repo.get!(Bree.Accounts.Organization, a.org_id)
    agent = Repo.get!(Agent, a.agent_id)
    decided(org, nil, request, agent, "expired")

    unless task_ended?(a),
      do:
        tell(
          agent,
          request,
          "Nobody decided on #{hosts_text(request)} in time, so it expired and those hosts stay closed. " <>
            "Carry on without them, or ask again only if the work can't be done otherwise."
        )

    :ok
  end

  @doc "Expires the requests nobody decided in time. The sweep expires every kind of approval."
  def expire_due, do: Approvals.expire_due()

  @doc "Ends a task's pending approvals and its grants' effect, when the task is cancelled."
  def task_ended(%Bree.Tasks.Task{} = task) do
    Approvals.task_ended(task.org_id, task.id)

    Repo.with_org(task.org_id, fn ->
      agent = Repo.get!(Agent, task.agent_id)
      Repo.after_commit(fn -> Agents.refresh_agent_egress(agent) end)
    end)

    :ok
  end

  ## Slack

  @impl true
  def recipients(%Approval{} = a) do
    owners =
      Repo.all(
        from p in Principal,
          where: p.org_id == ^a.org_id and p.role == "owner" and p.kind == "human"
      )

    asker =
      if member_may_approve?(a.org_id, a) and not Enum.any?(owners, &(&1.id == a.principal_id)),
        do: [Repo.get!(Principal, a.principal_id)],
        else: []

    owners ++ asker
  end

  @impl true
  def prompt(%Approval{} = a) do
    esc = &Approvals.Slack.esc/1
    for_ = Repo.get!(Principal, a.principal_id).name
    ctx = a.context || %{}
    d = a.details

    where =
      case ctx do
        %{"task" => %{"title" => title}, "repository" => repo} ->
          "#{esc.(for_)}'s task “#{esc.(title)}” in #{esc.(repo)}"

        %{"repository" => repo} when is_binary(repo) ->
          "#{esc.(for_)}'s #{ctx["agent_kind"]} agent in #{esc.(repo)}"

        _ ->
          "#{esc.(for_)}'s #{ctx["agent_kind"] || ""} agent"
      end

    "*An agent asks for network access* for #{where}.\n" <>
      "*Hosts:* " <>
      Enum.map_join(d["hosts"], ", ", &"`#{&1}`") <>
      " (#{d["mode"]}, port #{Enum.join(d["ports"], ", ")})\n" <>
      "*Its reason:* " <>
      esc.(a.summary) <>
      Approvals.Slack.recent(a) <>
      "\nRequest #{a.id}, open until #{Calendar.strftime(a.expires_at, "%H:%M UTC")}. Approve only hosts you'd let this work reach."
  end

  @impl true
  def option_label("task"), do: "Approve for this task"
  def option_label("baseline"), do: "Add to the baseline"

  @impl true
  def click_reply(_a, result) do
    case result do
      {:ok, %Approval{status: "approved", decision: "baseline"}} ->
        "Approved and added to the baseline. Running sandboxes get it within seconds."

      {:ok, %Approval{status: "approved"}} ->
        "Approved for this task. The agent is told, and gets it within seconds."

      {:ok, %Approval{status: "declined"}} ->
        "Declined. The agent is told."

      {:error, {:not_pending, s}} ->
        "That request is already #{s}."

      other ->
        Approvals.Slack.click_reply(other)
    end
  end

  ## Reading

  @doc "The request with its approval."
  def load(%Approval{} = a), do: %{Repo.get!(Request, a.id) | approval: a}
  def load(%Request{} = r), do: %{r | approval: Repo.get!(Approval, r.id)}

  @doc "Requests the caller may see: every one for an owner, those made for them otherwise."
  def list(%Scope{} = scope, filters \\ %{}) do
    filters = filters |> Map.put("kind", "network_access") |> Map.put_new("status", "all")
    Enum.map(Approvals.list(scope, filters), &load/1)
  end

  @doc "One request the caller may see."
  def get(%Scope{} = scope, id) do
    case Approvals.get(scope, id) do
      {:ok, %Approval{kind: "network_access"} = a} -> {:ok, load(a)}
      _ -> {:error, :not_found}
    end
  end

  @doc "A request as the API shows it."
  def view(%Request{approval: %Approval{} = a} = r) do
    names =
      Repo.all(
        from p in Principal,
          where: p.id in ^Enum.reject([a.principal_id, a.decided_by_id], &is_nil/1),
          select: {p.id, p.name}
      )
      |> Map.new()

    %{
      id: r.id,
      status: a.status,
      hosts: r.hosts,
      ports: r.ports,
      mode: r.mode,
      reason: r.reason,
      agent_id: a.agent_id,
      task_id: a.task_id,
      repository: a.context["repository"],
      for: names[a.principal_id],
      context: a.context,
      member_may_approve: member_may_approve?(r.org_id, r),
      scope: a.decision,
      rule_id: r.rule_id,
      decided_by: names[a.decided_by_id],
      decided_at: a.decided_at,
      expires_at: a.expires_at,
      created_at: r.inserted_at
    }
  end

  defp config(key, default),
    do: Application.get_env(:bree, __MODULE__, []) |> Keyword.get(key, default)
end
