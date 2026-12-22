defmodule Bree.Agents.Server do
  @moduledoc """
  The coordinator for one agent (ADR 0020). It provisions the agent's sandbox,
  sends each message to the harness as it arrives, follows the runner's log,
  tracks runs from the agent's state, answers the harness's requests from
  policy, and suspends the sandbox once the agent has nothing to do.

  An agent has one server among all core nodes: the one on the instance that
  holds its claim (ADR 0028). It's started on demand, wherever nobody live
  holds the claim, and stops after suspending; `Bree.Agents.Sweeper` starts
  one for any agent that has work and no live owner. Other nodes reach it
  with a broadcast, which is only a hint: the work is in the database.

  Setting a sandbox up and moving into another take a while, so each runs as
  a step in a process beside the server, which goes on answering. A step can
  be done again from the start: a server that stops in the middle of one, or
  its successor, picks it up from what the database says.

  A front agent whose conversation moves to another version of its profile
  (ADR 0040) gets a new session in a new sandbox, between runs, before its
  next message is sent. The new one is made while the agent still points at
  the old one, and one write swaps them, so there is always exactly one. The
  first message to the new session carries the conversation so far.

  When Substrate takes a sandbox's worker away, the sandbox has to be
  suspended, with its snapshot stored, or its work since the last one is
  lost. An agent with nothing in flight is suspended at once. One at work is
  given a little while to end its run or start a tool call, then suspended
  whatever it's doing, and woken again at once, on another worker. A sandbox
  that was lost all the same is returned to its last snapshot, and the
  people involved are told.
  """
  use GenServer, restart: :transient
  require Logger

  alias Bree.{Agents, Audit, Claims, Handoff, Policy, Profiles, Repo, Runner, Substrate}
  alias Bree.Accounts.{Organization, Principal}
  alias Bree.Agents.{Instructions, Provisioner, SetupError}

  @registry Bree.Agents.Registry
  @supervisor Bree.Agents.ServerSupervisor
  @poll_wait 25

  @handoff_version 1

  def start_link(arg),
    do: GenServer.start_link(__MODULE__, arg, name: via(elem(arg, 1)))

  def child_spec(arg),
    do: %{
      id: {__MODULE__, elem(arg, 1)},
      start: {__MODULE__, :start_link, [arg]},
      restart: :transient
    }

  @doc """
  Hands the agent's server here to another node (`Bree.Handoff`). Returns
  `{:ok, node, gap_ms}`, `{:cold, node}` when the other node starts it from
  the database, or `:none` when there's no other node: the server then runs on.
  """
  def hand_off(pid), do: GenServer.call(pid, :hand_off, 30_000)

  @doc false
  # Starts the agent's server here in standby, with the state its owner offers.
  def adopt({org_id, agent_id}, %{"v" => @handoff_version} = handed) do
    case DynamicSupervisor.start_child(@supervisor, {__MODULE__, {org_id, agent_id, handed}}) do
      {:ok, _pid} -> :ok
      _ -> :cold
    end
  end

  def adopt(_key, _handed), do: :cold

  @doc false
  def activate({_org_id, agent_id}, epoch) do
    with pid when is_pid(pid) <- whereis(agent_id), do: GenServer.call(pid, {:activate, epoch})
  end

  @doc false
  def start_cold({org_id, agent_id}), do: kick(%{id: agent_id, org_id: org_id})

  defp via(agent_id), do: {:via, Registry, {@registry, agent_id}}

  @doc "Tells the agent's server, wherever it runs, to look for queued work, starting one here if nobody owns the agent."
  def kick(%{id: agent_id, org_id: _} = agent) do
    Repo.after_commit(fn ->
      Phoenix.PubSub.broadcast(Bree.PubSub, topic(agent_id), :kick)
      if whereis(agent_id) == nil, do: ensure_started(agent)
    end)
  end

  @doc "Stops the agent's work in progress with ACP `session/cancel`."
  def stop(%{id: agent_id, org_id: _} = agent) do
    case whereis(agent_id) || ensure_started(agent) do
      pid when is_pid(pid) -> GenServer.call(pid, :stop, 60_000)
      {:ok, pid} -> GenServer.call(pid, :stop, 60_000)
      :elsewhere -> stop_elsewhere(agent)
      {:error, reason} -> {:error, "the agent's coordinator couldn't start: #{inspect(reason)}"}
    end
  end

  @doc false
  def stop_here(%{id: agent_id}) do
    case whereis(agent_id) do
      nil -> {:error, "the agent's coordinator has moved"}
      pid -> GenServer.call(pid, :stop, 60_000)
    end
  end

  defp stop_elsewhere(agent) do
    case Claims.owner_node("agent", agent.id) do
      nil ->
        {:error, "the agent's coordinator is changing nodes; try again"}

      node ->
        try do
          :erpc.call(node, __MODULE__, :stop_here, [agent], 60_000)
        catch
          _, reason ->
            {:error, "the agent's coordinator on #{node} can't be reached: #{inspect(reason)}"}
        end
    end
  end

  def whereis(agent_id) do
    case Registry.lookup(@registry, agent_id) do
      [{pid, _}] -> pid
      [] -> nil
    end
  rescue
    # Nothing is owned here while the node has no instance.
    ArgumentError -> nil
  end

  defp topic(agent_id), do: "agent-server:" <> agent_id

  # `:elsewhere` when a live instance other than this one owns the agent, or
  # this node has none.
  defp ensure_started(%{id: agent_id, org_id: org_id}) do
    case DynamicSupervisor.start_child(@supervisor, {__MODULE__, {org_id, agent_id}}) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      :ignore -> :elsewhere
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, {:noproc, _} -> :elsewhere
  end

  ## Server

  # In standby the server owns nothing and does nothing, until it's told the
  # agent's claim is its own, or finds that out, or finds it isn't.
  @impl true
  def init({org_id, agent_id, handed}) do
    Process.flag(:trap_exit, true)
    Repo.put_org(org_id)

    if Bree.Instance.draining?() do
      {:stop, :draining}
    else
      agent = Repo.get!(Agents.Agent, agent_id)
      Logger.metadata(org_id: agent.org_id, agent_id: agent.id, sandbox: agent.sandbox_name)
      Process.send_after(self(), :adopted?, adopt_ms())

      {:ok,
       %{
         state(agent_id, nil)
         | agent: agent,
           org: Repo.get!(Organization, agent.org_id),
           standby: handed
       }}
    end
  end

  def init({org_id, agent_id}) do
    Process.flag(:trap_exit, true)
    Repo.put_org(org_id)

    case Claims.acquire("agent", agent_id, org_id) do
      {:ok, claim} ->
        Claims.hold(claim)
        Runner.put_epoch(claim.epoch)
        Phoenix.PubSub.subscribe(Bree.PubSub, topic(agent_id))
        {:ok, state(agent_id, claim), {:continue, :boot}}

      :taken ->
        :ignore
    end
  end

  defp state(agent_id, claim) do
    %{
      agent_id: agent_id,
      claim: claim,
      agent: nil,
      org: nil,
      run: nil,
      restarted: false,
      follower: nil,
      idle: nil,
      unreachable_since: nil,
      wait_reason: nil,
      failed_at: nil,
      evict: nil,
      resuming: nil,
      crash_checked: nil,
      step: nil,
      standby: nil,
      held: false,
      move_after: nil
    }
  end

  @impl true
  def handle_continue(:boot, state) do
    agent = Repo.get!(Agents.Agent, state.agent_id)
    Logger.metadata(org_id: agent.org_id, agent_id: agent.id, sandbox: agent.sandbox_name)
    state = %{state | agent: agent, org: Repo.get!(Organization, agent.org_id)}
    state = %{state | run: Agents.open_run(agent.id)}
    {:noreply, state |> resume() |> follow() |> deliver()}
  end

  # The claim is this server's now: it goes on from where its last owner stopped.
  defp carry_on(%{standby: handed} = state, claim) do
    Claims.hold(claim)
    Runner.put_epoch(claim.epoch)
    Phoenix.PubSub.subscribe(Bree.PubSub, topic(state.agent_id))
    agent = Repo.get!(Agents.Agent, state.agent_id)

    %{
      state
      | claim: claim,
        standby: nil,
        agent: agent,
        run: Agents.open_run(agent.id),
        restarted: handed["restarted"] == true
    }
    |> resume()
    |> follow()
    |> deliver()
    |> settle()
  end

  # What a server before this one was in the middle of.
  defp resume(%{agent: %{status: "pending"}} = state), do: provision(state)

  defp resume(
         %{agent: %{status: "ready", pending_move: %{"build_id" => _} = move}, run: nil} = s
       ),
       do: move(s, move)

  defp resume(state), do: state

  @impl true
  def handle_cast(:kick, %{standby: nil} = state), do: {:noreply, deliver(state)}
  def handle_cast(:kick, state), do: {:noreply, state}

  @impl true
  def handle_call({:activate, epoch}, _from, %{standby: handed} = state) when is_map(handed) do
    claim = %Claims.Claim{
      kind: "agent",
      key: state.agent_id,
      org_id: state.org.id,
      instance_id: Bree.Instance.id(),
      epoch: epoch
    }

    {:reply, :ok, carry_on(state, claim)}
  end

  def handle_call({:activate, _epoch}, _from, state), do: {:reply, :ok, state}

  def handle_call(:hand_off, _from, %{standby: handed} = state) when is_map(handed),
    do: {:reply, :none, state}

  def handle_call(:hand_off, _from, state) do
    key = {state.org.id, state.agent_id}
    state = state |> stop_step() |> stop_following() |> flush_events() |> cancel_idle()

    handed = %{"v" => @handoff_version, "restarted" => state.restarted}

    case Handoff.offer(__MODULE__, key, state.claim, handed) do
      {:ok, _node, _gap} = handed_off ->
        {:stop, :normal, handed_off, state}

      {:cold, node} = cold ->
        for claim <- Claims.held(), do: Claims.release(claim)
        Handoff.cold(node, __MODULE__, key)
        {:stop, :normal, cold, state}

      :none ->
        {:reply, :none, state |> resume() |> follow() |> deliver()}
    end
  end

  def handle_call(:stop, _from, %{standby: handed} = state) when is_map(handed),
    do: {:reply, {:error, "the agent's coordinator is changing nodes; try again"}, state}

  def handle_call(:stop, _from, %{agent: %{status: "ready"}} = state) do
    cancel = %{
      jsonrpc: "2.0",
      method: "session/cancel",
      params: %{sessionId: state.agent.acp_session_id}
    }

    reply =
      case Runner.send_acp(target(state), cancel) do
        {:ok, _} -> :ok
        {:error, e} -> {:error, e.message}
      end

    {:reply, reply, state}
  end

  def handle_call(:stop, _from, state), do: {:reply, :ok, state}

  @impl true
  def handle_info(:kick, %{standby: nil} = state), do: {:noreply, deliver(state)}
  def handle_info(:kick, state), do: {:noreply, state}

  # Nobody said the claim was handed over: the database knows whether it was.
  def handle_info(:adopted?, %{standby: handed} = state) when is_map(handed) do
    case Claims.mine("agent", state.agent_id) do
      %Claims.Claim{} = claim -> {:noreply, carry_on(state, claim)}
      nil -> {:stop, :normal, state}
    end
  end

  def handle_info(:adopted?, state), do: {:noreply, state}

  def handle_info(:provision, %{agent: %{status: "pending"}, step: nil} = state),
    do: {:noreply, provision(state)}

  def handle_info(:provision, state), do: {:noreply, state}

  def handle_info({:step, :evict, result}, %{step: %{name: :evict}} = state),
    do: evicted(%{state | step: nil}, result)

  def handle_info({:step, name, result}, %{step: %{name: name}} = state),
    do: {:noreply, %{state | step: nil} |> stepped(name, result) |> follow() |> deliver()}

  def handle_info({:runner_event, event}, state), do: {:noreply, runner_event(event, state)}

  def handle_info(:idle, state) do
    cond do
      state.step != nil or Agents.busy?(state.agent.id) ->
        {:noreply, %{state | idle: nil}}

      state.agent.evicted_at ->
        {:noreply, evict(%{state | idle: nil})}

      true ->
        state = stop_following(state)
        suspend(state)
        {:stop, :normal, state}
    end
  end

  def handle_info(:evict, state), do: {:noreply, evict(%{state | evict: nil})}

  def handle_info({:unreachable, _why}, state), do: {:noreply, recover(state)}

  # The runner has seen a later owner. The database says whether there is
  # one: if not, the claim gets an epoch the runner takes, and the server
  # goes on from what the database says.
  def handle_info({:EXIT, pid, {:deposed, seen}}, %{follower: pid} = state) do
    state = stop_step(%{state | follower: nil})

    case is_integer(seen) && Claims.reacquire(state.claim, seen) do
      {:ok, claim} ->
        Runner.put_epoch(claim.epoch)
        {:noreply, %{state | claim: claim} |> resume() |> follow() |> deliver()}

      _ ->
        Logger.warning("the runner of #{state.agent.sandbox_name} has a later owner; stopping")
        {:stop, :normal, state}
    end
  end

  def handle_info({:EXIT, pid, reason}, %{follower: pid} = state) do
    Logger.warning("log follower for #{state.agent.sandbox_name} exited: #{inspect(reason)}")
    {:noreply, follow(%{state | follower: nil})}
  end

  def handle_info({:EXIT, pid, :normal}, %{step: %{pid: pid}} = state), do: {:noreply, state}

  # A step that failed takes the server with it: its next start does the step again.
  def handle_info({:EXIT, pid, reason}, %{step: %{pid: pid}} = state),
    do: {:stop, reason, state}

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  # Whoever needs the agent next can take it at once.
  @impl true
  def terminate(_reason, _state) do
    for claim <- Claims.held(), do: Claims.release(claim)
  catch
    _, _ -> :ok
  end

  ## Steps

  # A step under way is given up: whoever owns the agent next makes it again.
  defp stop_step(%{step: nil} = state), do: state

  defp stop_step(%{step: %{pid: pid}} = state) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
    %{state | step: nil}
  end

  # Runs `fun` beside the server, as the server: in its organization, fenced
  # by its claims, with its epoch. Its result comes back as `{:step, name, result}`.
  defp step(%{step: nil} = state, name, fun) do
    server = self()
    claims = Claims.held()
    epoch = Runner.epoch()
    org_id = state.org.id
    metadata = Logger.metadata()

    pid =
      spawn_link(fn ->
        Repo.put_org(org_id)
        Claims.fence(claims)
        Runner.put_epoch(epoch)
        Logger.metadata(metadata)
        send(server, {:step, name, fun.()})
      end)

    %{state | step: %{name: name, pid: pid}}
  end

  ## Provisioning

  defp provision(%{agent: agent, org: org} = state) do
    Agents.broadcast(agent.id, {:waiting, :setting_up})

    Bree.Activity.publish(org.id, "agent.setting_up", %{
      agent_id: agent.id,
      sandbox: agent.sandbox_name,
      agent_kind: agent.kind
    })

    step(state, :provision, fn -> set_up(agent, org) end)
  end

  # A failure once the sandbox may exist says so: `{:error, why, :sandbox}`.
  defp set_up(agent, org) do
    with {:ok, source} <- template_for(agent, org),
         {:ok, rules, session} <- plan(agent) do
      target = {org.atespace, agent.sandbox_name}

      with :ok <- create_sandbox(org.atespace, agent.sandbox_name, source),
           {:ok, _} <- Substrate.put_egress_policy(org.atespace, agent.sandbox_name, rules),
           {:ok, info} <- put_session(target, session, now_ms() + provision_wait_ms()),
           :ok <- checkout(target, agent) do
        {:ok, info["acp_session_id"]}
      else
        {:error, %SetupError{} = error} -> {:error, error, :sandbox}
        {:error, error} -> {:error, error_message(error), :sandbox}
      end
    end
  end

  defp plan(agent) do
    case Provisioner.plan(agent) do
      {:ok, rules, session} -> {:ok, rules, session}
      {:error, %SetupError{} = error} -> {:error, error}
      {:error, error} -> {:error, error_message(error)}
    end
  end

  defp stepped(%{agent: agent, org: org} = state, :provision, {:ok, session_id}) do
    Audit.record!(org.id, "agent.provisioned", agent_id: agent.id, subject: agent)

    agent =
      Agents.update_agent!(agent,
        status: "ready",
        last_error: nil,
        last_error_code: nil,
        acp_session_id: session_id
      )

    Agents.broadcast(agent.id, {:waiting, nil})

    Bree.Activity.publish(org.id, "agent.created", %{
      agent_id: agent.id,
      sandbox: agent.sandbox_name
    })

    if agent.kind == "task", do: Bree.Tasks.provisioned(agent)
    %{state | agent: agent}
  end

  defp stepped(state, :provision, {:wait, why}) do
    Logger.info("#{state.agent.sandbox_name} waits: #{why}")
    Agents.broadcast(state.agent.id, {:waiting, :setting_up})
    Process.send_after(self(), :provision, provision_retry_ms())
    state
  end

  defp stepped(state, :provision, {:error, why}), do: provision_failed(state, why)

  defp stepped(%{agent: agent, org: org} = state, :provision, {:error, why, :sandbox}) do
    put_away(agent, org, error_message(why))
    provision_failed(state, why)
  end

  defp stepped(state, :move, {move, result}), do: moved(state, move, result)

  defp stepped(state, :move_session, {version, result}),
    do: moved_session(state, version, result)

  defp stepped(state, :recover, result), do: recovered(state, result)

  # Task agents start from their task's build; front agents, and tasks in the generic environment, from the organization's runtime.
  defp template_for(%{kind: "task"} = agent, org) do
    case Repo.get_by!(Bree.Tasks.Task, agent_id: agent.id) do
      %{build_id: id} when is_binary(id) -> Bree.Builds.template(Bree.Builds.get(org.id, id))
      _ -> Bree.Runtimes.for_agent(org)
    end
  end

  defp template_for(_agent, org), do: Bree.Runtimes.for_agent(org)

  defp provision_failed(%{agent: agent, org: org} = state, why) do
    message = error_message(why)
    code = with %SetupError{code: code} <- why, do: code, else: (_ -> nil)
    Logger.error("provisioning #{agent.sandbox_name} failed: #{message}", error_code: code)

    Audit.record!(org.id, "agent.provisioned",
      agent_id: agent.id,
      subject: agent,
      outcome: "error",
      data: %{error: message, error_code: code}
    )

    %{
      state
      | agent:
          Agents.update_agent!(agent,
            status: "failed",
            last_error: message,
            last_error_code: code
          ),
        failed_at: now_ms()
    }
  end

  # A sandbox that never held a session holds nothing of anyone's, and its
  # keyed checkout would fail again: it's deleted, and a retry starts afresh.
  # One that held a session is only suspended.
  defp put_away(%{acp_session_id: nil} = agent, org, why) do
    Claims.check_now!()

    case Substrate.delete_actor(org.atespace, agent.sandbox_name) do
      {:ok, _} ->
        Audit.record!(org.id, "agent.sandbox_deleted",
          agent_id: agent.id,
          subject: agent,
          data: %{sandbox: agent.sandbox_name, reason: "setting it up failed: #{why}"}
        )

        Logger.info("deleted #{agent.sandbox_name}, whose setup failed")

      {:error, %Substrate.Error{code: :not_found}} ->
        :ok

      {:error, e} ->
        Logger.error(
          "deleting #{agent.sandbox_name}, whose setup failed, failed: #{error_message(e)}"
        )
    end
  end

  defp put_away(agent, org, _why) do
    Claims.check_now!()

    case Substrate.suspend_actor(org.atespace, agent.sandbox_name, :async) do
      {:ok, _} ->
        :ok

      {:error, %Substrate.Error{code: :not_found}} ->
        :ok

      {:error, e} ->
        Logger.error(
          "suspending #{agent.sandbox_name}, whose setup failed, failed: #{error_message(e)}"
        )
    end
  end

  # A task's workspace starts from a clone of its repository, made once per workspace.
  defp checkout(target, agent) do
    case Provisioner.checkout(agent) do
      nil ->
        :ok

      {repo, source, key} ->
        script = Provisioner.checkout_script(repo, source)

        case Runner.exec(target, %{command: script, timeout_s: 300}, "checkout-" <> key) do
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
  defp create_sandbox(atespace, name, {template, tag}),
    do: created(Substrate.fork_actor(atespace, name, template, tag))

  defp create_sandbox(atespace, name, template),
    do: created(Substrate.create_actor(atespace, name, template))

  defp created(result) do
    case result do
      {:ok, _} -> :ok
      {:error, %Substrate.Error{code: :already_exists}} -> :ok
      {:error, e} -> {:error, e}
    end
  end

  ## Messages

  defp deliver(%{agent: %{status: "deleted"}} = state), do: send_queued(state)

  defp deliver(%{step: %{name: :move_session}} = state), do: state

  defp deliver(%{agent: %{kind: "front", profile_version_id: id}, standby: nil} = state)
       when is_binary(id) do
    if Agents.queued_messages(state.agent.id) == [] do
      send_queued(state)
    else
      state = %{state | agent: Repo.get!(Agents.Agent, state.agent.id)}

      case Profiles.moves_to(state.agent) do
        nil -> state |> drop_next() |> send_queued()
        :none -> state |> fail_withdrawn("no version of it is active") |> settle()
        version -> change_version(state, version)
      end
    end
  end

  defp deliver(state), do: send_queued(state)

  # A deleted sandbox takes no more messages (ADR 0032).
  defp send_queued(%{agent: %{status: "deleted"} = agent} = state) do
    for message <- Agents.queued_messages(agent.id) do
      message
      |> Agents.update_message!(status: "failed", error: "the agent's sandbox was deleted")
      |> message_failed(agent)
    end

    settle(state)
  end

  # A new message retries setting up a failed sandbox, at most once per interval.
  defp send_queued(%{agent: %{status: "failed"} = agent} = state) do
    queued = Agents.queued_messages(agent.id)

    if queued != [] and retry_provision?(state) do
      provision(%{state | agent: Agents.update_agent!(agent, status: "pending")})
    else
      fail_queued(state, queued)
    end
  end

  # Nothing is sent while the agent moves: its messages go to where it ends up.
  defp send_queued(%{step: %{name: :move}} = state), do: state

  defp send_queued(%{agent: %{status: "ready"}} = state) do
    state = cancel_idle(state)

    Enum.reduce_while(Agents.queued_messages(state.agent.id), state, fn message, state ->
      case send_message(message, state) do
        {:ok, state} -> {:cont, state}
        {:retry, state} -> {:halt, state}
      end
    end)
    |> settle()
  end

  defp send_queued(state), do: state

  defp fail_queued(%{agent: agent} = state, queued) do
    for message <- queued do
      message
      |> Agents.update_message!(
        status: "failed",
        error: "the agent's sandbox could not be set up: #{agent.last_error}",
        error_code: agent.last_error_code
      )
      |> message_failed(agent)
    end

    settle(state)
  end

  defp retry_provision?(%{failed_at: nil}), do: true
  defp retry_provision?(%{failed_at: at}), do: now_ms() - at >= provision_retry_after_ms()

  defp send_message(message, state) do
    principal = Repo.get!(Principal, message.principal_id)

    [block] = Instructions.frame(message.body, principal.name, message.source, message.context)

    prompt = %{
      jsonrpc: "2.0",
      id: message.id,
      method: "session/prompt",
      params: %{
        sessionId: state.agent.acp_session_id,
        prompt: [%{block | text: background(state.agent) <> block.text}],
        idempotencyKey: message.id
      }
    }

    with {:ok, _} <- put_git(state, principal),
         {:ok, _} <- Runner.send_acp(target(state), prompt) do
      state = sent(state, message)
      waited(state, "woke")
      {:ok, %{state | unreachable_since: nil, wait_reason: nil, resuming: nil}}
    else
      # Waking needs a worker with room; one frees up when another agent goes idle.
      {:error, %{status: status} = e} when status in [nil, 502, 503, 504] ->
        since = state.unreachable_since || now_ms()

        if now_ms() - since < unreachable_wait_ms(state) do
          reason = waiting_reason(e.message)
          Logger.warning("#{state.agent.sandbox_name} is unreachable (#{e.message}); retrying")
          Agents.broadcast(state.agent.id, {:waiting, reason})

          Bree.Activity.publish(state.org.id, "agent.waiting", %{
            agent_id: state.agent.id,
            sandbox: state.agent.sandbox_name,
            reason: reason
          })

          Process.send_after(self(), :kick, 2_000)

          {:retry,
           %{state | unreachable_since: since, wait_reason: worse(state.wait_reason, reason)}}
        else
          waited(state, "gave up")
          failed(message, "the agent's sandbox stayed unreachable: #{e.message}", state)
          {:ok, %{state | unreachable_since: nil, wait_reason: nil}}
        end

      {:error, e} ->
        failed(message, e.message, state)
        {:ok, state}
    end
  end

  defp background(%{owes_background: true} = agent),
    do: Instructions.background(Agents.history(agent))

  defp background(_agent), do: ""

  defp sent(%{agent: agent} = state, message) do
    {:ok, agent} =
      Repo.transact(fn ->
        Agents.update_message!(message, status: "sent", sent_at: now())

        {:ok,
         if(agent.owes_background,
           do: Agents.update_agent!(agent, owes_background: false),
           else: agent
         )}
      end)

    %{state | agent: agent}
  end

  # A wait for a worker with room means the pool is too small for the load.
  defp worse(:no_room, _), do: :no_room
  defp worse(_, reason), do: reason

  defp waited(%{unreachable_since: nil}, _outcome), do: :ok

  defp waited(state, outcome) do
    ms = now_ms() - state.unreachable_since
    reason = state.wait_reason || :waking

    :telemetry.execute([:bree, :agent, :wake_wait], %{duration_ms: ms}, %{
      reason: reason,
      kind: state.agent.kind,
      outcome: outcome
    })

    Logger.info(
      "#{state.agent.sandbox_name} #{outcome} after waiting #{ms} ms" <>
        if(reason == :no_room, do: " for a worker with room", else: " to wake"),
      wait_reason: reason,
      waited_ms: ms,
      agent_kind: state.agent.kind
    )
  end

  defp waiting_reason(error) do
    if error =~ "no worker has room", do: :no_room, else: :waking
  end

  defp failed(message, error, state) do
    message
    |> Agents.update_message!(status: "failed", error: error)
    |> message_failed(state.agent)
  end

  defp message_failed(message, agent) do
    Bree.Tasks.message_failed(agent, message)
    Bree.Surfaces.message_failed(agent, message)
  end

  # Commits are by the person the agent acts for, at the task's repository's provider; without one, git refuses to commit.
  defp put_git(%{agent: %{kind: "task"} = agent} = state, principal) do
    task = Repo.get_by(Bree.Tasks.Task, agent_id: agent.id)
    Runner.put_git(target(state), task && Bree.Git.Gateway.commit_identity(task, principal))
  end

  defp put_git(_state, _principal), do: {:ok, %{}}

  ## The log

  # The runner numbers its own log; a moved agent's events continue after the old sandbox's.
  defp runner_event(event, state) do
    event = Map.update!(event, "seq", &(&1 + state.agent.seq_offset))
    reply = reply(state, event)

    # The runner takes one answer per request, so answering again after a crash is safe.
    if reply && event["seq"] > Agents.cursor(state.agent.id), do: answer(state, reply.response)

    # An entry is handled once: what it changes commits with the cursor, or not at all.
    {:ok, handled} =
      Repo.transact(fn ->
        if Agents.lock_cursor(state.agent.id) >= event["seq"] do
          {:ok, :handled_before}
        else
          state = opens_run(event, state)
          Agents.store_event!(state.agent, event, state.run && state.run.id)
          {:ok, handle_event(state, event, reply)}
        end
      end)

    case handled do
      :handled_before -> state
      {state, nil} -> turn_over(state)
      {state, ended} -> state |> after_run(ended) |> turn_over()
    end
  end

  defp turn_over(%{held: true} = state), do: deliver(%{state | held: false})
  defp turn_over(state), do: settle(state)

  # What the core answers to a request from the harness, decided before the entry is stored.
  defp reply(state, %{
         "type" => "acp",
         "from" => "agent",
         "message" => %{"id" => id, "method" => "session/request_permission", "params" => params}
       }) do
    {decision, option_id} = Policy.permission(state.agent, params)

    outcome =
      if option_id,
        do: %{outcome: "selected", optionId: option_id},
        else: %{outcome: "cancelled"}

    %{
      response: %{jsonrpc: "2.0", id: id, result: %{outcome: outcome}},
      audit: [
        outcome: Atom.to_string(decision),
        data: permission(state.agent, params, option_id)
      ]
    }
  end

  defp reply(_state, %{
         "type" => "acp",
         "from" => "agent",
         "message" => %{"id" => id, "method" => method}
       }) do
    %{
      response: %{
        jsonrpc: "2.0",
        id: id,
        error: %{code: -32601, message: "Bree doesn't support #{method}"}
      },
      audit: nil
    }
  end

  defp reply(_state, _event), do: nil

  defp permission(%{app_id: nil}, params, option_id),
    do: %{request: params["title"], option: option_id}

  defp permission(_app_agent, _params, option_id), do: %{option: option_id}

  # A run opens when the agent leaves idle, or takes in a message while idle.
  defp opens_run(event, %{run: nil} = state) do
    opens? =
      case {Agents.update_of(event), event} do
        {%{"sessionUpdate" => "state_update", "state" => s}, _}
        when s in ["running", "requires_action"] ->
          true

        {nil, %{"type" => "acp", "message" => %{"id" => id, "result" => %{"messageId" => _}}}} ->
          match?(%{status: "sent"}, Agents.get_message(state.agent.id, to_string(id)))

        _ ->
          false
      end

    if opens? do
      run = Agents.start_run!(state.agent)
      Logger.info("run started", run_id: run.id)
      %{state | run: run, restarted: false}
    else
      state
    end
  end

  defp opens_run(_event, state), do: state

  # Returns the state and the run the entry ended, if it ended one.
  defp handle_event(state, _event, %{audit: audit}) do
    if audit do
      principal = Agents.acting_principal(state.agent.id)

      Audit.record!(
        state.agent.org_id,
        "permission.decided",
        [principal_id: principal && principal.id, agent_id: state.agent.id] ++ audit
      )
    end

    {state, nil}
  end

  defp handle_event(
         state,
         %{"type" => "acp", "from" => from, "message" => message} = event,
         nil
       )
       when from in ["agent", "runner"] do
    case {message, Agents.update_of(event)} do
      {_, %{"sessionUpdate" => "state_update", "state" => "idle"} = update} ->
        end_run(state, update)

      {_, %{"sessionUpdate" => "tool_call"}} when state.agent.evicted_at != nil ->
        {%{state | evict: :now}, nil}

      {%{"id" => id} = response, _} when not is_map_key(response, "method") ->
        {answered(state, to_string(id), response), nil}

      _ ->
        {state, nil}
    end
  end

  defp handle_event(state, %{"type" => "harness_started", "resumed" => true}, nil),
    do: {%{state | restarted: state.run != nil}, nil}

  # The eviction is the agent's, not this server's: whoever owns it next goes on counting.
  defp handle_event(%{agent: agent} = state, %{"type" => "signal", "signal" => "SIGTERM"}, nil) do
    agent = Agents.update_agent!(agent, evicted_at: agent.evicted_at || now())
    {%{state | agent: agent}, nil}
  end

  defp handle_event(state, _event, nil), do: {state, nil}

  defp answered(state, id, response) do
    case Agents.get_message(state.agent.id, id) do
      %{status: "sent"} = message ->
        case response do
          %{"result" => %{"messageId" => acp_id}} ->
            Agents.update_message!(message,
              status: "inserted",
              acp_message_id: acp_id,
              run_id: state.run && state.run.id
            )

          %{"error" => %{"code" => -32800}} ->
            Agents.update_message!(message, status: "cancelled")

          %{"error" => error} ->
            failed(message, error["message"] || inspect(error), state)
        end

        state

      _ ->
        state
    end
  end

  defp end_run(%{run: nil} = state, _update), do: {state, nil}

  defp end_run(%{run: run} = state, update) do
    stop_reason = update["stopReason"]

    {status, error} =
      cond do
        stop_reason == "cancelled" ->
          {"cancelled", nil}

        stop_reason == "error" ->
          {"failed", get_in(update, ["error", "message"]) || "the agent failed"}

        stop_reason == nil and state.restarted ->
          {"failed", "the agent's harness restarted during the work"}

        true ->
          {"completed", nil}
      end

    run = Agents.end_run!(run, status: status, stop_reason: stop_reason, error: error)
    Logger.info("run #{status} (#{stop_reason || error})", run_id: run.id)
    Bree.Tasks.run_ended(state.agent, run)
    Bree.Extensions.AgentRuns.run_ended(state.agent, run)
    Bree.Surfaces.run_ended(state.agent, run)
    {%{state | run: nil, restarted: false}, run}
  end

  ## Moving (ADR 0022)

  defp after_run(state, run) do
    state = %{state | agent: Repo.get!(Agents.Agent, state.agent.id)}
    state = settle_previous(state, run)

    case state.agent.pending_move do
      %{"build_id" => _} = move when state.step == nil -> move(state, move)
      _ -> state
    end
  end

  # The old sandbox is kept until the first run in the new one ends: if it failed, the agent goes back.
  defp settle_previous(%{agent: %{previous_sandbox: nil}} = state, _run), do: state

  defp settle_previous(%{agent: %{kind: "front"}} = state, _run), do: drop_previous(state)

  defp settle_previous(%{agent: agent, org: org} = state, %{status: "failed"} = run) do
    old = {org.atespace, agent.previous_sandbox}

    case Runner.info(old) do
      {:ok, %{"last_seq" => last}} ->
        state = switch(state, agent.previous_sandbox, agent.event_cursor - last, nil)
        Substrate.delete_actor(org.atespace, agent.sandbox_name)
        Audit.record!(org.id, "agent.moved_back", agent_id: agent.id, subject: agent)

        notify(state, run_principal(run), """
        Your first run in the new sandbox failed (#{run.error}), so you're back in the sandbox you moved from, as it was then. Work you did since the move is not here.
        """)

      {:error, e} ->
        Logger.error("moving back to #{agent.previous_sandbox} failed: #{e.message}")
        %{state | agent: Agents.update_agent!(agent, previous_sandbox: nil)}
    end
  end

  defp settle_previous(%{agent: agent, org: org} = state, _run) do
    Claims.check_now!()
    Substrate.delete_actor(org.atespace, agent.previous_sandbox)
    %{state | agent: Agents.update_agent!(agent, previous_sandbox: nil)}
  end

  defp change_version(%{step: step} = state, _version) when step != nil,
    do: %{state | held: true}

  defp change_version(%{agent: %{acp_session_id: nil} = agent} = state, version) do
    agent =
      Agents.update_agent!(agent,
        profile_version_id: version.id,
        model: version.model,
        pending_move: nil
      )

    deliver(%{state | agent: agent, failed_at: nil})
  end

  defp change_version(state, version) do
    cond do
      state.run != nil or Agents.sent_messages(state.agent.id) != [] ->
        settle(%{state | held: true})

      state.move_after != nil and now_ms() < state.move_after ->
        settle(state)

      true ->
        move_session(state, version)
    end
  end

  defp move_session(%{agent: agent, org: org} = state, version) do
    Agents.broadcast(agent.id, {:waiting, :setting_up})
    state = cancel_idle(%{state | held: false})
    step(state, :move_session, fn -> {version, new_session(agent, org, version)} end)
  end

  defp new_session(agent, org, version) do
    with :ok <- drop_sandbox(org, agent, agent.next_sandbox),
         :ok <- drop_sandbox(org, agent, agent.previous_sandbox) do
      sandbox = Agents.sandbox_name("front", Runner.epoch())

      agent =
        Agents.update_agent!(agent,
          next_sandbox: sandbox,
          next_profile_version_id: version.id
        )

      set_up(
        %{
          agent
          | sandbox_name: sandbox,
            profile_version_id: version.id,
            model: version.model,
            acp_session_id: nil
        },
        org
      )
    end
  end

  defp moved_session(state, version, {:ok, session_id}) do
    state = state |> stop_following() |> flush_events()
    agent = Repo.get!(Agents.Agent, state.agent.id)
    from = agent.profile_version_id
    labels = Profiles.labels([from, version.id])

    pending =
      if agent.pending_move["profile_version_id"] != version.id, do: agent.pending_move

    {:ok, moved} =
      Repo.transact(fn ->
        moved =
          Agents.update_agent!(agent,
            sandbox_name: agent.next_sandbox,
            previous_sandbox: agent.sandbox_name,
            next_sandbox: nil,
            next_profile_version_id: nil,
            profile_version_id: version.id,
            model: version.model,
            acp_session_id: session_id,
            seq_offset: agent.event_cursor,
            status: "ready",
            pending_move: pending,
            owes_background: true,
            evicted_at: nil,
            last_error: nil,
            last_error_code: nil
          )

        Audit.record!(agent.org_id, "agent.profile_moved",
          agent_id: agent.id,
          subject: agent,
          data: %{
            profile: labels[version.id].profile,
            from: labels[from].version,
            to: labels[version.id].version
          }
        )

        {:ok, moved}
      end)

    Logger.metadata(sandbox: moved.sandbox_name)
    Agents.broadcast(moved.id, {:waiting, nil})
    drop_previous(%{state | agent: moved, unreachable_since: nil, move_after: nil})
  end

  defp moved_session(state, _version, {:wait, why}) do
    Logger.info("moving to another version waits: #{why}")
    state = %{state | move_after: now_ms() + provision_retry_ms()}
    Process.send_after(self(), :kick, provision_retry_ms())
    state
  end

  defp moved_session(state, version, {:error, why, :sandbox}),
    do: moved_session(state, version, {:error, why})

  defp moved_session(%{org: org} = state, version, {:error, why}) do
    agent = Repo.get!(Agents.Agent, state.agent.id)
    message = error_message(why)
    Logger.error("moving to another version of the profile failed: #{message}")
    drop_sandbox(org, agent, agent.next_sandbox)
    agent = Agents.update_agent!(agent, next_sandbox: nil, next_profile_version_id: nil)

    Audit.record!(org.id, "agent.profile_moved",
      agent_id: agent.id,
      subject: agent,
      outcome: "error",
      data: %{profile: Profiles.labels([version.id])[version.id].profile, error: message}
    )

    if Profiles.of(agent).withdrawn_at do
      code = with %SetupError{code: code} <- why, do: code, else: (_ -> nil)

      fail_withdrawn(
        %{state | agent: agent},
        "a new session couldn't be set up: " <> message,
        code
      )
    else
      %{state | agent: Agents.update_agent!(agent, pending_move: nil)}
    end
  end

  defp fail_withdrawn(%{agent: agent} = state, why, code \\ nil) do
    error = "the profile's version was withdrawn and " <> why

    for queued <- Agents.queued_messages(agent.id) do
      queued
      |> Agents.update_message!(status: "failed", error: error, error_code: code)
      |> message_failed(agent)
    end

    state
  end

  defp drop_next(%{agent: %{next_sandbox: next} = agent, step: nil} = state)
       when is_binary(next) do
    case drop_sandbox(state.org, agent, next) do
      :ok ->
        agent = Agents.update_agent!(agent, next_sandbox: nil, next_profile_version_id: nil)
        %{state | agent: agent}

      {:error, _} ->
        state
    end
  end

  defp drop_next(state), do: state

  defp drop_previous(%{agent: %{kind: "front", previous_sandbox: old} = agent} = state)
       when is_binary(old) do
    case drop_sandbox(state.org, agent, old) do
      :ok -> %{state | agent: Agents.update_agent!(agent, previous_sandbox: nil)}
      {:error, _} -> state
    end
  end

  defp drop_previous(state), do: state

  defp drop_sandbox(_org, _agent, nil), do: :ok

  defp drop_sandbox(org, agent, sandbox) do
    Claims.check_now!()

    case Substrate.delete_actor(org.atespace, sandbox) do
      {:ok, _} ->
        Audit.record!(org.id, "agent.sandbox_deleted",
          agent_id: agent.id,
          subject: agent,
          data: %{sandbox: sandbox, reason: "its conversation moved to another profile version"}
        )

        :ok

      {:error, %Substrate.Error{code: :not_found}} ->
        :ok

      {:error, e} ->
        Logger.error("deleting #{sandbox} failed: #{error_message(e)}")
        {:error, "deleting sandbox #{sandbox} failed: #{error_message(e)}"}
    end
  end

  # The move stays pending until it's made or has failed, so a server that
  # stops in the middle of one leaves it to the next.
  defp move(%{agent: agent, org: org} = state, move) do
    Logger.info("moving to build #{move["build_id"]}")

    step(state, :move, fn ->
      {move, Bree.Workspaces.move(agent, org, move, &Provisioner.plan(agent, build: &1))}
    end)
  end

  defp moved(%{org: org} = state, move, result) do
    agent = Repo.get!(Agents.Agent, state.agent.id)
    state = %{state | agent: agent}
    principal = Repo.get!(Principal, move["principal_id"])
    carry = move["carry"] || []

    case result do
      {:ok, build, sandbox, services, repository} ->
        old = agent.sandbox_name

        state =
          switch(state, sandbox, agent.event_cursor, old, pending_move: nil, next_sandbox: nil)

        Bree.Tasks.moved(agent, build)
        Substrate.suspend_actor(org.atespace, old, :async)

        Audit.record!(org.id, "agent.moved",
          principal_id: principal.id,
          agent_id: agent.id,
          subject: build,
          data: %{from: old, to: sandbox, carry: carry, repository: repository}
        )

        Logger.info("moved to #{sandbox}", sandbox: sandbox)

        notify(
          state,
          principal,
          Bree.Workspaces.moved_message(build, carry, services),
          "moved:" <> sandbox
        )

      {:error, message} ->
        Logger.warning("moving failed: #{message}")
        agent = Agents.update_agent!(agent, pending_move: nil, next_sandbox: nil)

        Audit.record!(org.id, "agent.moved",
          principal_id: principal.id,
          agent_id: agent.id,
          outcome: "error",
          data: %{build_id: move["build_id"], error: message}
        )

        notify(%{state | agent: agent}, principal, """
        Moving to build #{move["build_id"]} failed: #{message}
        You're still in the same sandbox, with everything as it was.
        """)
    end
  end

  # Points the agent at another sandbox and follows that sandbox's log.
  defp switch(state, sandbox, seq_offset, previous, also \\ []) do
    state = stop_following(state)
    state = flush_events(state)

    agent =
      Agents.update_agent!(
        state.agent,
        [sandbox_name: sandbox, seq_offset: seq_offset, previous_sandbox: previous] ++ also
      )

    Logger.metadata(sandbox: sandbox)
    follow(%{state | agent: agent})
  end

  defp flush_events(state) do
    receive do
      {:runner_event, event} -> flush_events(runner_event(event, state))
    after
      0 -> state
    end
  end

  defp notify(state, principal, body, key \\ nil) do
    {:ok, _} = Agents.send_message(state.agent, principal, body, "core", key: key)
    state
  end

  # The run's last sender, or whoever asked for the task: never Bree in someone's place.
  defp run_principal(run) do
    case Agents.run_messages(run.id) do
      [] ->
        task = Repo.get_by!(Bree.Tasks.Task, agent_id: run.agent_id)
        Repo.get!(Principal, task.requested_by_id)

      messages ->
        Repo.get!(Principal, List.last(messages).principal_id)
    end
  end

  defp answer(state, response) do
    case Runner.send_acp(target(state), response) do
      {:ok, _} -> :ok
      {:error, e} -> Logger.warning("answering the harness failed: #{e.message}")
    end

    state
  end

  # Suspend once there's nothing in flight.
  defp settle(state) do
    state = evict(state)
    if Agents.busy?(state.agent.id), do: cancel_idle(state), else: schedule_idle(state)
  end

  ## Eviction

  defp evict(%{agent: %{evicted_at: at, status: "ready"}, standby: nil} = state)
       when at != nil do
    left = eviction_wait_ms() - DateTime.diff(now(), at, :millisecond)

    cond do
      match?(%{name: :evict}, state.step) ->
        state

      state.step == nil and not Agents.busy?(state.agent.id) ->
        suspend_evicted(state, "it has nothing in flight")

      state.evict == :now ->
        suspend_evicted(state, "its agent started a tool call")

      left <= 0 ->
        suspend_evicted(state, "its agent is still at work after #{eviction_wait_ms()} ms")

      state.evict == nil ->
        Logger.info("#{state.agent.sandbox_name} is being evicted while its agent works")
        %{state | evict: Process.send_after(self(), :evict, left)}

      true ->
        state
    end
  end

  defp evict(state), do: state

  # The snapshot is stored before the suspend returns, which takes a while.
  defp suspend_evicted(%{agent: agent, org: org} = state, why) do
    Logger.info("#{agent.sandbox_name} is being evicted; suspending it: #{why}")
    if is_reference(state.evict), do: Process.cancel_timer(state.evict)
    state = %{state | evict: nil} |> stop_step() |> stop_following() |> cancel_idle()

    step(state, :evict, fn ->
      Claims.check_now!()
      Substrate.suspend_actor(org.atespace, agent.sandbox_name, :sync)
    end)
  end

  defp evicted(%{agent: agent, org: org} = state, {:ok, _}) do
    at_work? = Agents.busy?(agent.id)
    agent = Agents.update_agent!(agent, evicted_at: nil)

    Audit.record!(org.id, "agent.evicted",
      agent_id: agent.id,
      subject: agent,
      data: %{sandbox: agent.sandbox_name, at_work: at_work?}
    )

    state = %{state | agent: agent}

    # Following its log wakes the sandbox, on a worker that isn't going away.
    if at_work?,
      do: {:noreply, %{state | resuming: now_ms()} |> follow() |> deliver()},
      else: {:stop, :normal, state}
  end

  defp evicted(state, {:error, e}) do
    Logger.error(
      "suspending #{state.agent.sandbox_name}, which is being evicted, failed: #{e.message}"
    )

    Process.send_after(self(), :evict, eviction_retry_ms())
    {:noreply, state |> follow() |> recover()}
  end

  ## A sandbox that's lost

  # Asked when the sandbox can't be reached: Substrate knows whether it crashed.
  defp recover(%{step: nil, standby: nil, agent: %{status: "ready"} = agent, org: org} = state) do
    if state.crash_checked == nil or now_ms() - state.crash_checked >= crash_check_ms() do
      target = target(state)
      state = stop_following(%{state | crash_checked: now_ms()})

      step(state, :recover, fn ->
        with {:ok, %{state: :crashed} = sandbox} <-
               Substrate.get_actor(org.atespace, agent.sandbox_name),
             :ok <- Claims.check_now!(),
             {:ok, _} <- Substrate.revert_actor(org.atespace, agent.sandbox_name),
             {:ok, info} <- wake(target, now_ms() + provision_wait_ms()) do
          {:reverted, sandbox.crash_message, info}
        else
          {:ok, _sandbox} -> :fine
          {:error, e} -> {:error, e.message}
        end
      end)
    else
      state
    end
  end

  defp recover(state), do: state

  defp wake(target, deadline) do
    case Runner.info(target) do
      {:error, %{status: status}} = error when status in [nil, 502, 503, 504] ->
        if now_ms() < deadline do
          Process.sleep(1_000)
          wake(target, deadline)
        else
          error
        end

      result ->
        result
    end
  end

  defp recovered(state, :fine), do: state

  defp recovered(state, {:error, why}) do
    Logger.error(
      "#{state.agent.sandbox_name} can't be reached, and asking Substrate about it failed: #{why}"
    )

    state
  end

  # The sandbox is as it was at its last snapshot: its log too, which the core has read further.
  defp recovered(%{agent: agent, org: org} = state, {:reverted, crash, info}) do
    Logger.error("#{agent.sandbox_name} crashed (#{crash}); it's back at its last snapshot")
    lost = "the agent's sandbox was lost with the machine it ran on"

    for message <- Agents.sent_messages(agent.id), do: failed(message, lost, state)

    principal =
      if state.run, do: run_principal(state.run), else: Agents.acting_principal(agent.id)

    state =
      if state.run do
        run = Agents.end_run!(state.run, status: "failed", error: lost)
        Bree.Tasks.run_ended(agent, run)
        Bree.Extensions.AgentRuns.run_ended(agent, run)
        Bree.Surfaces.run_ended(agent, run)
        %{state | run: nil, restarted: false}
      else
        state
      end

    set_up? = info["acp_session_id"] == agent.acp_session_id
    read = Agents.cursor(agent.id)

    agent =
      Agents.update_agent!(agent,
        seq_offset: read - info["last_seq"],
        evicted_at: nil,
        status: if(set_up?, do: "ready", else: "pending")
      )

    Audit.record!(org.id, "agent.reverted",
      agent_id: agent.id,
      subject: agent,
      data: %{sandbox: agent.sandbox_name, crash: crash}
    )

    state = %{state | agent: agent}

    state =
      if principal do
        notify(
          state,
          principal,
          """
          Your sandbox was lost with the machine it ran on. You're in it as it was when it was last suspended: files you changed since then, and anything you didn't push, are not here. Check what's there before you go on, and say what was lost to whoever you're working for.
          """,
          "reverted:#{agent.sandbox_name}:#{read}"
        )
      else
        state
      end

    if set_up?, do: state, else: provision(state)
  end

  ## Following the log

  defp follow(%{follower: nil, agent: %{status: "ready"}} = state) do
    server = self()
    target = target(state)
    cursor = max(Repo.get!(Agents.Agent, state.agent.id).event_cursor - state.agent.seq_offset, 0)
    epoch = state.claim.epoch

    follower =
      spawn_link(fn ->
        Runner.put_epoch(epoch)
        follow_loop(server, target, cursor)
      end)

    %{state | follower: follower}
  end

  defp follow(state), do: state

  defp follow_loop(server, target, cursor) do
    Process.put(:cursor, cursor)

    result =
      Runner.stream_log(target, cursor, @poll_wait, fn event ->
        Process.put(:cursor, event["seq"])
        send(server, {:runner_event, event})
      end)

    case result do
      {:error, %{error: "stale_owner"} = e} ->
        exit({:deposed, e[:epoch]})

      {:error, e} ->
        Logger.warning("following #{elem(target, 1)}: #{e.message}")
        send(server, {:unreachable, e.message})
        Process.sleep(1_000)

      _ ->
        :ok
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
    %{state | idle: Process.send_after(self(), :idle, idle_ms(state.agent))}
  end

  defp schedule_idle(state), do: state

  defp cancel_idle(%{idle: nil} = state), do: state

  defp cancel_idle(%{idle: ref} = state) do
    Process.cancel_timer(ref)
    %{state | idle: nil}
  end

  defp suspend(%{agent: %{status: "ready"} = agent, org: org}) do
    Claims.check_now!()

    case Substrate.suspend_actor(org.atespace, agent.sandbox_name, :async) do
      {:ok, _} -> :ok
      {:error, e} -> Logger.warning("suspending #{agent.sandbox_name} failed: #{e.message}")
    end
  end

  defp suspend(_state), do: :ok

  # A sandbox woken after an eviction waits for a worker with room while its pool is replaced.
  defp unreachable_wait_ms(%{resuming: nil}), do: provision_wait_ms()
  defp unreachable_wait_ms(_state), do: config(:eviction_resume_wait_ms, 30 * 60_000)

  defp eviction_wait_ms, do: config(:eviction_wait_ms, 90_000)
  defp eviction_retry_ms, do: config(:eviction_retry_ms, 5_000)
  defp crash_check_ms, do: config(:crash_check_ms, 15_000)
  defp config(key, default), do: Application.get_env(:bree, __MODULE__, [])[key] || default

  # A front agent is light: it suspends as each turn ends, freeing its worker.
  defp idle_ms(%{kind: "front"}), do: config(:front_idle_ms, 0)
  defp idle_ms(_agent), do: config(:idle_ms, 30_000)
  defp adopt_ms, do: Application.get_env(:bree, __MODULE__, [])[:adopt_ms] || 2_000

  defp provision_wait_ms,
    do: Application.get_env(:bree, __MODULE__, [])[:provision_wait_ms] || 120_000

  defp provision_retry_ms,
    do: Application.get_env(:bree, __MODULE__, [])[:provision_retry_ms] || 5_000

  defp provision_retry_after_ms,
    do: Application.get_env(:bree, __MODULE__, [])[:provision_retry_after_ms] || 30_000

  defp target(%{org: org, agent: agent}), do: {org.atespace, agent.sandbox_name}

  defp error_message(m) when is_binary(m), do: m
  defp error_message(%{message: m}), do: m
  defp error_message(other), do: inspect(other)

  defp now, do: DateTime.utc_now()
end
