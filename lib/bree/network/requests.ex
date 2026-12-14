defmodule Bree.Network.Requests do
  @moduledoc """
  Agents asking a person for network access (ADR 0033). Off unless an owner
  turns it on, for the kinds of agent and the repositories they choose.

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

  import Ecto.Query
  require Logger
  alias Bree.{Agents, Audit, Network, Repo, Scope}
  alias Bree.Accounts.Principal
  alias Bree.Agents.Agent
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
           :ok <- within_limits(agent) do
        case pending_same(agent, allow) do
          %Request{} = r ->
            {:ok,
             "You already asked for #{hosts_text(r)}; it's waiting for #{approvers_text(r)}."}

          nil ->
            insert(org, agent, principal, repo, allow, reason)
        end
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
        from r in Request,
          where: r.agent_id == ^agent.id,
          select:
            {filter(count(r.id), r.status == "pending"),
             filter(count(r.id), r.inserted_at > ^hour_ago)}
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
        where:
          r.agent_id == ^agent.id and r.status == "pending" and r.hosts == ^a["hosts"] and
            r.ports == ^a["ports"] and r.mode == ^a["mode"],
        limit: 1
    )
  end

  defp insert(org, agent, principal, repo, allow, reason) do
    task = Repo.get_by(Bree.Tasks.Task, agent_id: agent.id)
    timeout = config(:timeout_minutes, 30)

    {:ok, request} =
      Repo.transact(fn ->
        request =
          Repo.insert!(%Request{
            org_id: org.id,
            agent_id: agent.id,
            task_id: task && task.id,
            principal_id: principal.id,
            hosts: allow["hosts"],
            ports: allow["ports"],
            mode: allow["mode"],
            reason: reason,
            context: context(agent, task, repo),
            status: "pending",
            expires_at: DateTime.add(DateTime.utc_now(), timeout * 60)
          })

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
      task_id: request.task_id,
      hosts: request.hosts,
      ports: request.ports,
      mode: request.mode,
      reason: reason,
      for: principal.name,
      member_may_approve: member_may_approve?(org.id, request)
    })

    Logger.info("network access requested",
      org_id: org.id,
      agent_id: agent.id,
      task_id: request.task_id,
      request_id: request.id,
      hosts: request.hosts
    )

    Repo.after_commit(fn -> Bree.Network.Approvals.request(request) end)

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
  def member_may_approve?(org_id, %Request{hosts: hosts}) do
    ceiling = Network.settings(org_id).member_ceiling
    Enum.all?(hosts, &(Host.covered?(ceiling, &1) and not Host.broad?(&1)))
  end

  ## Deciding

  @doc """
  Approves a pending request, for `task` (default) or the `baseline`. Owners
  may approve anything; the person the agent acts for, a request within the
  member ceiling, for its task.
  """
  def approve(%Scope{} = scope, id, decision \\ "task") do
    decide(scope, id, {:approve, decision || "task"})
  end

  @doc "Declines a pending request, for an owner or the person the agent acts for."
  def decline(%Scope{} = scope, id), do: decide(scope, id, :decline)

  defp decide(%Scope{org: org, principal: principal}, id, decision) do
    Repo.with_org(org.id, fn ->
      Repo.transact(fn ->
        with %Principal{kind: "human"} <- principal || {:error, :forbidden},
             {:ok, request} <- locked(org.id, id),
             :ok <- still_pending(request),
             :ok <- may_decide(org.id, principal, request, decision) do
          apply_decision(org, principal, request, decision)
        else
          %Principal{} -> {:error, :forbidden}
          other -> other
        end
      end)
    end)
  end

  defp locked(org_id, id) do
    with {:ok, id} <- Ecto.UUID.cast(id || ""),
         %Request{} = r <-
           Repo.one(
             from r in Request, where: r.id == ^id and r.org_id == ^org_id, lock: "FOR UPDATE"
           ) do
      {:ok, r}
    else
      _ -> {:error, :not_found}
    end
  end

  defp still_pending(%Request{status: "pending"} = r) do
    cond do
      DateTime.before?(r.expires_at, DateTime.utc_now()) -> {:error, {:not_pending, "expired"}}
      task_ended?(r) -> {:error, {:not_pending, "ended"}}
      true -> :ok
    end
  end

  defp still_pending(%Request{status: s}), do: {:error, {:not_pending, s}}

  defp task_ended?(%Request{task_id: nil}), do: false

  defp task_ended?(%Request{task_id: id}),
    do: Repo.one(from t in Bree.Tasks.Task, where: t.id == ^id, select: t.status) == "cancelled"

  defp may_decide(_org_id, %Principal{role: "owner"}, _r, decision)
       when decision == :decline or decision in [{:approve, "task"}, {:approve, "baseline"}],
       do: :ok

  defp may_decide(_org_id, _p, _r, {:approve, s}) when s not in ["task", "baseline"],
    do: {:error, {:invalid, "the scope is task or baseline"}}

  defp may_decide(_org_id, _p, _r, {:approve, "baseline"}),
    do: {:error, {:forbidden, "only an owner can add to the organization's baseline"}}

  defp may_decide(org_id, %Principal{id: id}, %Request{principal_id: id} = r, decision) do
    cond do
      decision == :decline ->
        :ok

      member_may_approve?(org_id, r) ->
        :ok

      true ->
        {:error,
         {:forbidden,
          "#{Enum.join(r.hosts, ", ")} is beyond what members may approve; an owner decides"}}
    end
  end

  defp may_decide(_org_id, _p, _r, _decision),
    do:
      {:error,
       {:forbidden, "only an owner, or the person the agent is working for, can decide this"}}

  defp apply_decision(org, principal, request, {:approve, scope}) do
    agent = Repo.get!(Agent, request.agent_id)
    rule = if scope == "baseline", do: add_to_baseline(org, principal, agent, request)

    request =
      request
      |> Ecto.Changeset.change(
        status: "approved",
        scope: scope,
        rule_id: rule && rule.id,
        decided_by_id: principal.id,
        decided_at: DateTime.utc_now()
      )
      |> Repo.update!()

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

    {:ok, request}
  end

  defp apply_decision(org, principal, request, :decline) do
    agent = Repo.get!(Agent, request.agent_id)

    request =
      request
      |> Ecto.Changeset.change(
        status: "declined",
        decided_by_id: principal.id,
        decided_at: DateTime.utc_now()
      )
      |> Repo.update!()

    decided(org, principal, request, agent, "declined")

    tell(
      agent,
      request,
      "#{principal.name} declined #{hosts_text(request)}. Those hosts stay closed: carry on without them, " <>
        "or explain in your summary what you couldn't do and why."
    )

    {:ok, request}
  end

  defp where_text(%Request{context: %{"repository" => repo}}) when is_binary(repo),
    do: " in #{repo}"

  defp where_text(_), do: ""

  defp add_to_baseline(org, principal, agent, request) do
    repos = if r = request.context["repository"], do: [r], else: []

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
    Audit.record!(org.id, "network." <> outcome,
      principal_id: principal && principal.id,
      agent_id: agent.id,
      subject: request,
      data: %{
        hosts: request.hosts,
        ports: request.ports,
        mode: request.mode,
        scope: request.scope
      }
    )

    Bree.Activity.publish(org.id, "network.decided", %{
      request_id: request.id,
      agent_id: agent.id,
      task_id: request.task_id,
      hosts: request.hosts,
      outcome: outcome,
      scope: request.scope,
      by: principal && principal.name
    })

    Logger.info("network request #{outcome}",
      org_id: org.id,
      agent_id: agent.id,
      task_id: request.task_id,
      request_id: request.id,
      principal_id: principal && principal.id,
      scope: request.scope
    )
  end

  # Told as the person the agent was acting for when it asked, once the decision is committed.
  defp tell(agent, request, body) do
    Repo.after_commit(fn ->
      Repo.with_org(agent.org_id, fn ->
        sender = Repo.get!(Principal, request.principal_id)

        {:ok, _} =
          Agents.send_message(agent, sender, body, "core", key: "network-request:" <> request.id)
      end)
    end)
  end

  ## Endings

  @doc "Expires the requests nobody decided in time, in every organization. Run by the sweep."
  def expire_due do
    now = DateTime.utc_now()

    due =
      Repo.system(fn ->
        Repo.all(
          from r in Request,
            where: r.status == "pending" and r.expires_at <= ^now,
            select: {r.org_id, r.id},
            limit: 500
        )
      end)

    for {org_id, id} <- due, do: expire(org_id, id)
    :ok
  end

  defp expire(org_id, id) do
    Repo.with_org(org_id, fn ->
      Repo.transact(fn ->
        with {:ok, %Request{status: "pending"} = request} <- locked(org_id, id) do
          org = Repo.get!(Bree.Accounts.Organization, org_id)
          agent = Repo.get!(Agent, request.agent_id)
          request = request |> Ecto.Changeset.change(status: "expired") |> Repo.update!()
          decided(org, nil, request, agent, "expired")

          unless task_ended?(request),
            do:
              tell(
                agent,
                request,
                "Nobody decided on #{hosts_text(request)} in time, so it expired and those hosts stay closed. " <>
                  "Carry on without them, or ask again only if the work can't be done otherwise."
              )

          {:ok, request}
        else
          _ -> {:ok, nil}
        end
      end)
    end)
  end

  @doc "Ends a task's pending requests and its grants' effect, when the task is cancelled."
  def task_ended(%Bree.Tasks.Task{} = task) do
    Repo.with_org(task.org_id, fn ->
      Repo.update_all(
        from(r in Request, where: r.task_id == ^task.id and r.status == "pending"),
        set: [status: "ended", updated_at: DateTime.utc_now()]
      )

      agent = Repo.get!(Agent, task.agent_id)
      Repo.after_commit(fn -> Agents.refresh_agent_egress(agent) end)
    end)

    :ok
  end

  ## Reading

  @doc "Requests the caller may see: every one for an owner, those made for them otherwise."
  def list(%Scope{org: org, principal: principal}, filters \\ %{}) do
    Repo.with_org(org.id, fn ->
      from(r in Request, where: r.org_id == ^org.id, order_by: [desc: r.inserted_at], limit: 100)
      |> mine(principal)
      |> then(&if(s = filters["status"], do: where(&1, [r], r.status == ^s), else: &1))
      |> Repo.all()
    end)
  end

  @doc "One request the caller may see."
  def get(%Scope{org: org, principal: principal}, id) do
    Repo.with_org(org.id, fn ->
      with {:ok, id} <- Ecto.UUID.cast(id || ""),
           %Request{} = r <-
             from(r in Request, where: r.id == ^id and r.org_id == ^org.id)
             |> mine(principal)
             |> Repo.one() do
        {:ok, r}
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  defp mine(query, %Principal{role: "owner"}), do: query
  defp mine(query, %Principal{id: id}), do: where(query, [r], r.principal_id == ^id)

  @doc "A request as the API shows it."
  def view(%Request{} = r) do
    names =
      Repo.all(
        from p in Principal,
          where: p.id in ^Enum.reject([r.principal_id, r.decided_by_id], &is_nil/1),
          select: {p.id, p.name}
      )
      |> Map.new()

    %{
      id: r.id,
      status: r.status,
      hosts: r.hosts,
      ports: r.ports,
      mode: r.mode,
      reason: r.reason,
      agent_id: r.agent_id,
      task_id: r.task_id,
      repository: r.context["repository"],
      for: names[r.principal_id],
      context: r.context,
      member_may_approve: member_may_approve?(r.org_id, r),
      scope: r.scope,
      rule_id: r.rule_id,
      decided_by: names[r.decided_by_id],
      decided_at: r.decided_at,
      expires_at: r.expires_at,
      created_at: r.inserted_at
    }
  end

  defp config(key, default),
    do: Application.get_env(:bree, __MODULE__, []) |> Keyword.get(key, default)
end
