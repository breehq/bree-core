defmodule Bree.Agents.Server do
  @moduledoc """
  The turn coordinator for one agent. It provisions the agent's actor, runs queued
  turns one at a time, follows the runner's event log while a turn runs, answers
  permission requests from policy, and suspends the actor once the agent is idle.

  Started on demand and stops after suspending; `Bree.Agents.Sweeper` restarts any
  agent that has work but no server.
  """
  use GenServer, restart: :transient
  require Logger

  alias Bree.{Agents, Audit, Policy, Repo, Runner, Substrate}
  alias Bree.Accounts.{Organization, Principal}
  alias Bree.Agents.{Instructions, Provisioner}

  @registry Bree.Agents.Registry
  @supervisor Bree.Agents.ServerSupervisor
  @poll_wait 25

  def start_link({_org_id, agent_id} = key),
    do: GenServer.start_link(__MODULE__, key, name: via(agent_id))

  def child_spec({_org_id, agent_id} = key),
    do: %{
      id: {__MODULE__, agent_id},
      start: {__MODULE__, :start_link, [key]},
      restart: :transient
    }

  defp via(agent_id), do: {:via, Registry, {@registry, agent_id}}

  @doc "Makes sure the agent's server runs and looks for queued work."
  def kick(%{id: _, org_id: _} = agent) do
    with {:ok, pid} <- ensure_started(agent), do: GenServer.cast(pid, :kick)
  end

  def cancel(%{id: _, org_id: _} = agent, turn_id) do
    with {:ok, pid} <- ensure_started(agent), do: GenServer.call(pid, {:cancel, turn_id})
  end

  def whereis(agent_id) do
    case Registry.lookup(@registry, agent_id) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  defp ensure_started(%{id: agent_id, org_id: org_id}) do
    case DynamicSupervisor.start_child(@supervisor, {__MODULE__, {org_id, agent_id}}) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, reason} -> {:error, reason}
    end
  end

  ## Server

  @impl true
  def init({org_id, agent_id}) do
    Process.flag(:trap_exit, true)
    Repo.put_org(org_id)

    {:ok,
     %{
       agent_id: agent_id,
       agent: nil,
       org: nil,
       running: nil,
       follower: nil,
       idle: nil,
       unreachable_since: nil
     }, {:continue, :boot}}
  end

  @impl true
  def handle_continue(:boot, state) do
    agent = Repo.get!(Agents.Agent, state.agent_id)
    state = %{state | agent: agent, org: Repo.get!(Organization, agent.org_id)}
    state = if agent.status == "pending", do: provision(state), else: state

    state =
      case Agents.running_turn(agent.id) do
        nil -> state
        turn -> follow(%{state | running: turn})
      end

    {:noreply, start_next(state)}
  end

  @impl true
  def handle_cast(:kick, state), do: {:noreply, start_next(state)}

  @impl true
  def handle_call({:cancel, turn_id}, _from, state) do
    turn = Agents.get_turn!(state.agent, turn_id)

    reply =
      case turn.status do
        "queued" ->
          Agents.update_turn!(turn, status: "cancelled", completed_at: now())
          :ok

        "running" ->
          case Runner.cancel_turn(target(state), turn.id) do
            {:ok, _} -> :ok
            {:error, e} -> {:error, e.message}
          end

        _ ->
          {:error, "the turn has already ended"}
      end

    {:reply, reply, state}
  end

  @impl true
  def handle_info(:kick, state), do: {:noreply, start_next(state)}

  def handle_info(:provision, %{agent: %{status: "pending"}} = state),
    do: {:noreply, state |> provision() |> start_next()}

  def handle_info(:provision, state), do: {:noreply, state}

  def handle_info({:runner_event, event}, state) do
    Agents.store_event!(state.agent, event)
    {:noreply, handle_event(event, state)}
  end

  def handle_info(:idle, %{running: nil} = state) do
    if Agents.has_queued_or_running?(state.agent.id) do
      {:noreply, start_next(%{state | idle: nil})}
    else
      suspend(state)
      {:stop, :normal, state}
    end
  end

  def handle_info(:idle, state), do: {:noreply, %{state | idle: nil}}

  def handle_info({:EXIT, pid, reason}, %{follower: pid} = state) do
    Logger.warning("event follower for #{state.agent.actor_name} exited: #{inspect(reason)}")
    {:noreply, follow(%{state | follower: nil})}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  ## Provisioning

  defp provision(%{agent: agent, org: org} = state) do
    case template_for(agent, org) do
      {:ok, template} ->
        provision(state, template)

      {:wait, why} ->
        Logger.info("#{agent.actor_name} waits: #{why}")
        Process.send_after(self(), :provision, provision_retry_ms())
        state

      {:error, why} ->
        provision_failed(state, why)
    end
  end

  # Task agents start from their task's build; front agents, and tasks in the generic environment, from the organization's runtime.
  defp template_for(%{kind: "task"} = agent, org) do
    case Repo.get_by!(Bree.Tasks.Task, agent_id: agent.id) do
      %{build_id: id} when is_binary(id) -> Bree.Builds.template(Bree.Builds.get(org.id, id))
      _ -> Bree.Runtimes.for_agent(org)
    end
  end

  defp template_for(_agent, org), do: Bree.Runtimes.for_agent(org)

  defp provision(%{agent: agent, org: org} = state, source) do
    target = {org.atespace, agent.actor_name}

    result =
      with {:ok, rules, session} <- Provisioner.plan(agent),
           :ok <- create_actor(org.atespace, agent.actor_name, source),
           {:ok, _} <- Substrate.put_egress_policy(org.atespace, agent.actor_name, rules),
           {:ok, _} <- put_session(target, session, now_ms() + provision_wait_ms()),
           :ok <- checkout(target, agent) do
        :ok
      end

    case result do
      :ok ->
        Audit.record!(org.id, "agent.provisioned", agent_id: agent.id, subject: agent)
        %{state | agent: Agents.update_agent!(agent, status: "ready", last_error: nil)}

      {:error, error} ->
        provision_failed(state, error_message(error))
    end
  end

  defp provision_failed(%{agent: agent, org: org} = state, message) do
    Logger.error("provisioning #{agent.actor_name} failed: #{message}")

    Audit.record!(org.id, "agent.provisioned",
      agent_id: agent.id,
      subject: agent,
      outcome: "error",
      data: %{error: message}
    )

    %{state | agent: Agents.update_agent!(agent, status: "failed", last_error: message)}
  end

  # A task's workspace starts from a clone of its repository, made once per workspace.
  defp checkout(target, agent) do
    case Provisioner.repository(agent) do
      nil ->
        :ok

      repo ->
        task = Repo.get_by!(Bree.Tasks.Task, agent_id: agent.id)
        script = Provisioner.checkout_script(repo, task)

        case Runner.exec(target, %{command: script, timeout_s: 300}) do
          {:ok, %{"exit_code" => 0}} ->
            :ok

          {:ok, %{"output" => output}} ->
            {:error,
             "checking out #{repo.path} failed: #{String.slice(output || "", -2000, 2000)}"}

          {:error, e} ->
            {:error, e}
        end
    end
  end

  # A new sandbox isn't reachable through the router at once.
  defp put_session(target, session, deadline) do
    case Runner.put_session(target, session) do
      {:error, %{status: status}} = error when status in [nil, 502, 503, 504] ->
        if now_ms() < deadline do
          Process.sleep(1_000)
          put_session(target, session, deadline)
        else
          error
        end

      result ->
        result
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  # A built environment's workspace forks from its warm tag.
  defp create_actor(atespace, name, {template, tag}),
    do: created(Substrate.fork_actor(atespace, name, template, tag))

  defp create_actor(atespace, name, template),
    do: created(Substrate.create_actor(atespace, name, template))

  defp created(result) do
    case result do
      {:ok, _} -> :ok
      {:error, %Substrate.Error{code: :already_exists}} -> :ok
      {:error, e} -> {:error, e}
    end
  end

  ## Turns

  defp start_next(%{running: nil, agent: %{status: "failed"} = agent} = state) do
    case Agents.next_queued_turn(agent.id) do
      nil ->
        schedule_idle(state)

      turn ->
        turn =
          Agents.update_turn!(turn,
            status: "failed",
            error: "the agent's sandbox could not be set up: #{agent.last_error}",
            completed_at: now()
          )

        Bree.Tasks.turn_ended(agent, turn)
        start_next(state)
    end
  end

  defp start_next(%{running: nil, agent: %{status: "ready"}} = state) do
    case Agents.next_queued_turn(state.agent.id) do
      nil -> schedule_idle(state)
      turn -> start_turn(turn, cancel_idle(state))
    end
  end

  defp start_next(state), do: state

  # Commits are by the turn's principal at the task's repository's provider; without one, git refuses to commit.
  defp put_git(body, %{kind: "task"} = agent, principal) do
    task = Repo.get_by(Bree.Tasks.Task, agent_id: agent.id)

    case task && Bree.Git.Gateway.turn_identity(task, principal) do
      %{name: _, email: _} = identity -> Map.put(body, :git, identity)
      _ -> body
    end
  end

  defp put_git(body, _agent, _principal), do: body

  defp start_turn(turn, state) do
    message = Agents.message_for(turn)
    principal = Repo.get!(Principal, turn.principal_id)

    body =
      %{
        turn_id: turn.id,
        principal: %{id: principal.id, display_name: principal.name},
        prompt: Instructions.frame(message.body, principal.name, message.source)
      }
      |> put_git(state.agent, principal)

    case Runner.start_turn(target(state), body) do
      {:ok, %{"state" => "running"}} ->
        turn = Agents.update_turn!(turn, status: "running", started_at: now())
        follow(%{state | running: turn, unreachable_since: nil})

      {:ok, %{"state" => _ended}} ->
        follow(%{state | running: turn, unreachable_since: nil})

      {:error, %{error: "busy", message: message}} ->
        Logger.warning("#{state.agent.actor_name} is busy: #{message}; retrying")
        Process.send_after(self(), :kick, 2_000)
        state

      # Waking needs a worker with room; one frees up when another agent goes idle.
      {:error, %{status: status} = e} when status in [nil, 502, 503, 504] ->
        since = state.unreachable_since || now_ms()

        if now_ms() - since < provision_wait_ms() do
          Logger.warning("#{state.agent.actor_name} is unreachable (#{e.message}); retrying")
          Process.send_after(self(), :kick, 2_000)
          %{state | unreachable_since: since}
        else
          fail_turn(turn, "the agent's sandbox stayed unreachable: #{e.message}", state)
        end

      {:error, e} ->
        fail_turn(turn, e.message, state)
    end
  end

  defp fail_turn(turn, error, state) do
    turn = Agents.update_turn!(turn, status: "failed", error: error, completed_at: now())
    Bree.Tasks.turn_ended(state.agent, turn)
    start_next(%{state | unreachable_since: nil})
  end

  defp handle_event(%{"type" => "permission_request"} = event, state) do
    {decision, option_id} = Policy.permission(state.agent, event["acp"])

    Audit.record!(state.agent.org_id, "permission.decided",
      principal_id: state.running && state.running.principal_id,
      agent_id: state.agent.id,
      outcome: Atom.to_string(decision),
      data: %{request: get_in(event, ["acp", "toolCall", "title"]), option: option_id}
    )

    case Runner.answer_permission(target(state), event["request_id"], option_id) do
      {:ok, _} -> :ok
      {:error, e} -> Logger.warning("answering a permission request failed: #{e.message}")
    end

    state
  end

  defp handle_event(
         %{"type" => type, "turn_id" => turn_id} = event,
         %{running: %{id: turn_id}} = state
       )
       when type in ["turn_completed", "turn_failed"] do
    turn =
      Agents.update_turn!(state.running,
        status: if(type == "turn_completed", do: "completed", else: "failed"),
        stop_reason: event["stop_reason"],
        error: event["error"],
        completed_at: now()
      )

    Bree.Tasks.turn_ended(state.agent, turn)
    state = stop_following(%{state | running: nil})
    start_next(state)
  end

  defp handle_event(_event, state), do: state

  ## Following the event log

  defp follow(%{follower: nil} = state) do
    server = self()
    target = target(state)
    cursor = Repo.get!(Agents.Agent, state.agent.id).event_cursor
    %{state | follower: spawn_link(fn -> follow_loop(server, target, cursor) end)}
  end

  defp follow(state), do: state

  defp follow_loop(server, target, cursor) do
    Process.put(:cursor, cursor)

    result =
      Runner.stream_events(target, cursor, @poll_wait, fn event ->
        Process.put(:cursor, event["seq"])
        send(server, {:runner_event, event})
      end)

    with {:error, e} <- result do
      Logger.warning("following #{elem(target, 1)}: #{e.message}")
      Process.sleep(1_000)
    end

    follow_loop(server, target, Process.get(:cursor))
  end

  defp stop_following(%{follower: nil} = state), do: state

  defp stop_following(%{follower: pid} = state) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
    %{state | follower: nil}
  end

  ## Idle and suspend

  defp schedule_idle(%{idle: nil} = state) do
    %{state | idle: Process.send_after(self(), :idle, idle_ms())}
  end

  defp schedule_idle(state), do: state

  defp cancel_idle(%{idle: nil} = state), do: state

  defp cancel_idle(%{idle: ref} = state) do
    Process.cancel_timer(ref)
    %{state | idle: nil}
  end

  defp suspend(%{agent: %{status: "ready"} = agent, org: org}) do
    case Substrate.suspend_actor(org.atespace, agent.actor_name, :async) do
      {:ok, _} -> :ok
      {:error, e} -> Logger.warning("suspending #{agent.actor_name} failed: #{e.message}")
    end
  end

  defp suspend(_state), do: :ok

  defp idle_ms, do: Application.get_env(:bree, __MODULE__, [])[:idle_ms] || 30_000

  defp provision_wait_ms,
    do: Application.get_env(:bree, __MODULE__, [])[:provision_wait_ms] || 120_000

  defp provision_retry_ms,
    do: Application.get_env(:bree, __MODULE__, [])[:provision_retry_ms] || 5_000

  defp target(%{org: org, agent: agent}), do: {org.atespace, agent.actor_name}

  defp error_message(m) when is_binary(m), do: m
  defp error_message(%{message: m}), do: m
  defp error_message(other), do: inspect(other)

  defp now, do: DateTime.utc_now()
end
