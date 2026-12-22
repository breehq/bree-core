defmodule Bree.Agents do
  @moduledoc """
  Agent sessions, the messages sent to them, their runs and their events
  (ADR 0020). A message is sent to its agent as soon as it can be, whatever the
  agent is doing; `Bree.Agents.Server` sends it and follows the agent's log.
  """

  import Ecto.Query
  require Logger
  alias Bree.{Audit, Repo}
  alias Bree.Accounts.{Organization, Principal}
  alias Bree.Agents.{Agent, Event, Run, Server}
  alias Bree.Conversations.Message

  @pubsub Bree.PubSub

  def topic(%Agent{id: id}), do: topic(id)
  def topic(agent_id) when is_binary(agent_id), do: "agent:" <> agent_id

  @doc """
  Subscribes the caller to what happens to the agent: `{:message, id}`,
  `{:run, id}`, `{:event, seq, run_id}` and `{:waiting, reason}` while a
  message waits for its sandbox (`:setting_up`, `:waking` or `:no_room`). They're hints that say what to read,
  and one can be lost: whoever follows an agent reads by cursor, and on a timer.
  """
  def subscribe(agent), do: Phoenix.PubSub.subscribe(@pubsub, topic(agent))

  def broadcast(agent_id, message),
    do: Repo.after_commit(fn -> Phoenix.PubSub.broadcast(@pubsub, topic(agent_id), message) end)

  @doc """
  Creates a pending agent. The sandbox is created when the agent's server first
  runs. Front agents belong to a conversation; task agents to their task.
  """
  def create_agent!(%Organization{} = org, conversation_id, kind, opts \\ [])
      when kind in ["front", "task", "run"] do
    Repo.insert!(%Agent{
      org_id: org.id,
      conversation_id: conversation_id,
      app_id: opts[:app_id],
      kind: kind,
      profile_version_id: opts[:profile] && opts[:profile].id,
      harness: opts[:harness] || "claude-code",
      model: opts[:model] || (opts[:profile] && opts[:profile].model),
      trial_tools: opts[:trial_tools],
      sandbox_name: sandbox_name(kind),
      status: "pending"
    })
  end

  @doc """
  A new sandbox name for an agent of `kind`. One a coordinator makes for itself
  carries the `epoch` it made it at (ADR 0028).
  """
  def sandbox_name(kind, epoch \\ nil) do
    suffix = :crypto.strong_rand_bytes(8) |> Base.encode32(case: :lower, padding: false)
    "#{String.first(kind)}-#{suffix}" <> if(epoch, do: "-e#{epoch}", else: "")
  end

  def update_agent!(%Agent{} = agent, attrs),
    do: agent |> Ecto.Changeset.change(attrs) |> Repo.update!()

  @doc """
  Sends a message to an agent as `principal`. `source` is `"human"`,
  `"front_agent"`, `"core"` or `"app"`. `conversation:` is where it was said: a front
  agent's own conversation, or for a task, the conversation its outcome goes
  to (none when sent to the task directly). With `key:`, the agent is sent the
  message once, however often this is called.
  """
  def send_message(%Agent{} = agent, %Principal{} = principal, body, source, opts \\ []) do
    case opts[:key] && Repo.get_by(Message, agent_id: agent.id, key: opts[:key]) do
      %Message{} = sent -> {:ok, sent}
      _ -> insert_message(agent, principal, body, source, opts)
    end
  end

  defp insert_message(agent, principal, body, source, opts) do
    conversation_id =
      if agent.kind == "front", do: agent.conversation_id, else: opts[:conversation]

    %Message{
      org_id: agent.org_id,
      conversation_id: conversation_id,
      agent_id: agent.id,
      principal_id: principal.id,
      source: source,
      key: opts[:key],
      status: "queued"
    }
    |> Message.changeset(%{body: body, context: opts[:context]})
    |> Repo.insert()
    |> case do
      {:ok, message} ->
        Audit.record!(agent.org_id, "message.sent",
          principal_id: principal.id,
          agent_id: agent.id,
          subject: message,
          data: Map.new([source: source] ++ Keyword.take(opts, [:via]))
        )

        broadcast(agent.id, {:message, message.id})
        Server.kick(agent)
        {:ok, message}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  @doc "Stops the agent's work in progress and drops the messages it hasn't taken in."
  def stop(%Agent{} = agent, %Principal{} = principal) do
    drop_queued(agent, principal)
    Server.stop(agent)
  end

  @doc "Records that the agent is stopped and drops the messages it hasn't taken in."
  def drop_queued(%Agent{} = agent, principal \\ nil) do
    Audit.record!(agent.org_id, "agent.stopped",
      principal_id: principal && principal.id,
      agent_id: agent.id
    )

    Repo.update_all(
      from(m in Message, where: m.agent_id == ^agent.id and m.status == "queued"),
      set: [status: "cancelled"]
    )
  end

  def queued_messages(agent_id) do
    Repo.all(
      from m in Message,
        where: m.agent_id == ^agent_id and m.status == "queued",
        order_by: [asc: m.inserted_at, asc: m.id]
    )
  end

  @doc "The agent's messages its harness was sent and hasn't answered, oldest first."
  def sent_messages(agent_id) do
    Repo.all(
      from m in Message,
        where: m.agent_id == ^agent_id and m.status == "sent",
        order_by: m.inserted_at
    )
  end

  def get_message(agent_id, id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> Repo.get_by(Message, id: id, agent_id: agent_id)
      :error -> nil
    end
  end

  def update_message!(%Message{} = message, attrs) do
    message = message |> Ecto.Changeset.change(attrs) |> Repo.update!()
    broadcast(message.agent_id, {:message, message.id})
    message
  end

  @doc "Whether the agent has messages it hasn't taken in, or work in progress."
  def busy?(agent_id) do
    Repo.exists?(
      from m in Message, where: m.agent_id == ^agent_id and m.status in ["queued", "sent"]
    ) or open_run(agent_id) != nil
  end

  def open_run(agent_id),
    do: Repo.one(from r in Run, where: r.agent_id == ^agent_id and r.status == "running")

  def start_run!(%Agent{} = agent) do
    run =
      Repo.insert!(%Run{
        org_id: agent.org_id,
        agent_id: agent.id,
        profile_version_id: agent.profile_version_id,
        status: "running",
        started_at: DateTime.utc_now()
      })

    label = Bree.Profiles.labels([run.profile_version_id])[run.profile_version_id]
    principal = acting_principal(agent.id)

    Audit.record!(agent.org_id, "run.started",
      principal_id: principal && principal.id,
      agent_id: agent.id,
      subject: run,
      data: Map.take(label, [:profile, :version])
    )

    broadcast(agent.id, {:run, run.id})

    Bree.Activity.publish(agent.org_id, "run.started", %{
      agent_id: agent.id,
      sandbox: agent.sandbox_name,
      agent_kind: agent.kind,
      run_id: run.id,
      profile: label.profile,
      version: label.version
    })

    run
  end

  def end_run!(%Run{} = run, attrs) do
    run =
      run
      |> Ecto.Changeset.change(Keyword.put(attrs, :ended_at, DateTime.utc_now()))
      |> Repo.update!()

    broadcast(run.agent_id, {:run, run.id})

    Bree.Activity.publish(run.org_id, "run.ended", %{
      agent_id: run.agent_id,
      run_id: run.id,
      status: run.status,
      error: publishable_error(run)
    })

    run
  end

  defp publishable_error(%Run{error: nil}), do: nil

  defp publishable_error(%Run{agent_id: agent_id, error: error}) do
    if Repo.exists?(from a in Agent, where: a.id == ^agent_id and not is_nil(a.app_id)),
      do: nil,
      else: error
  end

  def run_messages(run_id),
    do: Repo.all(from m in Message, where: m.run_id == ^run_id, order_by: m.inserted_at)

  def latest_run(agent_id),
    do:
      Repo.one(
        from r in Run,
          where: r.agent_id == ^agent_id,
          order_by: [desc: r.started_at, desc: r.id],
          limit: 1
      )

  def recent_runs(agent_id, limit),
    do:
      Repo.all(
        from r in Run,
          where: r.agent_id == ^agent_id,
          order_by: [desc: r.started_at, desc: r.id],
          limit: ^limit
      )

  @doc "The agent's latest messages, newest first, each with its sender's name."
  def recent_messages(agent_id, limit) do
    Repo.all(
      from m in Message,
        join: p in Principal,
        on: p.id == m.principal_id,
        where: m.agent_id == ^agent_id,
        order_by: [desc: m.inserted_at, desc: m.id],
        limit: ^limit,
        select: {m, p.name}
    )
  end

  @doc """
  What was said in a front agent's conversation, oldest first: the messages it
  took in, as it was given them, and what it answered. No tool calls or output.
  Each is `{when, speaker, text}`.
  """
  def history(%Agent{id: id}) do
    said =
      for {m, name} <- taken_in(id, 200),
          do: {m.sent_at, {:person, name, m.source}, m.body}

    runs = Enum.reject(recent_runs(id, 100), &(&1.status == "running"))
    withdrawn = Bree.Profiles.withdrawn_runs(Enum.map(runs, & &1.id))

    replied =
      for run <- runs, text = run_text(run.id), text != "" do
        who = if MapSet.member?(withdrawn, run.id), do: :withdrawn, else: :agent
        {run.ended_at, who, text}
      end

    Enum.sort_by(said ++ replied, &elem(&1, 0), DateTime)
  end

  defp taken_in(agent_id, limit) do
    Repo.all(
      from m in Message,
        join: p in Principal,
        on: p.id == m.principal_id,
        where: m.agent_id == ^agent_id and m.status == "inserted",
        order_by: [desc: m.sent_at, desc: m.id],
        limit: ^limit,
        select: {m, p.name}
    )
  end

  @doc "Messages the agent hasn't taken in yet."
  def pending_count(agent_id),
    do:
      Repo.aggregate(
        from(m in Message, where: m.agent_id == ^agent_id and m.status in ["queued", "sent"]),
        :count
      )

  def runs_count(agent_id),
    do: Repo.aggregate(from(r in Run, where: r.agent_id == ^agent_id), :count)

  @doc """
  Who the agent acts for: the sender of the latest message it was sent, unless
  the run that message joined has ended. Nil between runs.
  """
  def acting_principal(agent_id) do
    Repo.one(
      from m in Message,
        left_join: r in Run,
        on: r.id == m.run_id,
        join: p in Principal,
        on: p.id == m.principal_id,
        where:
          m.agent_id == ^agent_id and m.status in ["sent", "inserted"] and
            (is_nil(m.run_id) or r.status == "running"),
        order_by: [desc: m.sent_at, desc: m.id],
        limit: 1,
        select: p
    )
  end

  @doc "The `seq` of the last log entry handled for the agent."
  def cursor(agent_id),
    do: Repo.one!(from a in Agent, where: a.id == ^agent_id, select: a.event_cursor)

  @doc "`cursor/1`, held against other writers until the transaction ends."
  def lock_cursor(agent_id) do
    Repo.one!(
      from a in Agent, where: a.id == ^agent_id, select: a.event_cursor, lock: "FOR UPDATE"
    )
  end

  @doc """
  Stores a log entry in `run_id` and moves the agent's cursor to it. Called in
  the transaction that holds `lock_cursor/1` and makes the entry's changes, so
  the cursor only ever covers entries that were handled.
  """
  def store_event!(%Agent{} = agent, %{"seq" => seq, "type" => type} = raw, run_id) do
    event =
      Repo.insert!(%Event{
        org_id: agent.org_id,
        agent_id: agent.id,
        run_id: run_id,
        seq: seq,
        type: type,
        payload: raw
      })

    Repo.update_all(from(a in Agent, where: a.id == ^agent.id), set: [event_cursor: seq])
    broadcast(agent.id, {:event, seq, run_id})
    Bree.Activity.agent_entry(agent, raw, run_id)
    event
  end

  def list_events(agent_id, after_seq, limit \\ 500) do
    Repo.all(
      from e in Event,
        where: e.agent_id == ^agent_id and e.seq > ^after_seq,
        order_by: e.seq,
        limit: ^limit
    )
  end

  @doc "The ACP `session/update` an event carries, or nil."
  def update_of(%{"type" => "acp", "message" => %{"method" => "session/update", "params" => p}}),
    do: p["update"]

  def update_of(_), do: nil

  @doc "The agent's text output in a run: its messages in order, a blank line apart."
  def run_text(run_id) do
    Repo.all(
      from e in Event,
        where: e.run_id == ^run_id and e.type == "acp",
        order_by: e.seq,
        select: e.payload
    )
    |> Enum.reduce({[], %{}}, fn payload, {order, texts} ->
      case update_of(payload) do
        %{"sessionUpdate" => "agent_message_chunk", "messageId" => id, "content" => c} ->
          {if(Map.has_key?(texts, id), do: order, else: [id | order]),
           Map.update(texts, id, text(c), &(&1 <> text(c)))}

        %{"sessionUpdate" => "agent_message", "messageId" => id, "content" => content} ->
          {if(Map.has_key?(texts, id), do: order, else: [id | order]),
           Map.put(texts, id, content |> List.wrap() |> Enum.map_join(&text/1))}

        _ ->
          {order, texts}
      end
    end)
    |> then(fn {order, texts} ->
      order
      |> Enum.reverse()
      |> Enum.map(&String.trim(texts[&1]))
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n\n")
    end)
  end

  defp text(%{"type" => "text", "text" => t}), do: t
  defp text(_), do: ""

  @doc "Agents with work in flight in every organization, for restarting their servers."
  def agents_with_work do
    Repo.system(fn ->
      messages =
        from m in Message,
          where: m.status in ["queued", "sent"],
          distinct: true,
          select: %{id: m.agent_id, org_id: m.org_id}

      runs =
        from r in Run,
          where: r.status == "running",
          distinct: true,
          select: %{id: r.agent_id, org_id: r.org_id}

      Enum.uniq(Repo.all(messages) ++ Repo.all(runs))
    end)
  end

  @doc """
  Deletes the agent's sandbox for good, with its snapshots, for `reason`, as
  `principal` (ADR 0032). It's done holding the agent's claim (ADR 0028), so
  no coordinator runs it meanwhile, and only while it has nothing in flight.
  Returns `:busy` when its coordinator runs or it has work: try again later.
  """
  def delete_sandbox(%Agent{status: "deleted"}, _principal, _reason), do: :ok

  def delete_sandbox(%Agent{} = agent, %Principal{} = principal, reason) do
    if Server.whereis(agent.id) do
      :busy
    else
      case Bree.Claims.acquire("agent", agent.id, agent.org_id) do
        :taken ->
          :busy

        {:ok, claim} ->
          Bree.Claims.hold(claim)

          try do
            delete_held(Repo.get!(Agent, agent.id), principal, reason)
          after
            Bree.Claims.release(claim)
          end
      end
    end
  end

  defp delete_held(%Agent{status: "deleted"}, _principal, _reason), do: :ok

  defp delete_held(agent, principal, reason) do
    if busy?(agent.id) do
      :busy
    else
      atespace = Repo.get!(Organization, agent.org_id).atespace

      sandboxes =
        Enum.reject([agent.sandbox_name, agent.previous_sandbox, agent.next_sandbox], &is_nil/1)

      meta = [org_id: agent.org_id, agent_id: agent.id, agent_kind: agent.kind]
      Bree.Claims.check_now!()

      case Enum.find_value(sandboxes, &delete_sandbox(atespace, &1)) do
        nil ->
          Repo.transact(fn ->
            update_agent!(agent, status: "deleted", previous_sandbox: nil, next_sandbox: nil)

            Audit.record!(agent.org_id, "agent.sandbox_deleted",
              principal_id: principal.id,
              agent_id: agent.id,
              subject: agent,
              data: %{sandboxes: sandboxes, reason: reason}
            )

            {:ok, :ok}
          end)

          Logger.info("sandbox deleted: #{reason}", meta ++ [sandbox: agent.sandbox_name])
          :ok

        {sandbox, message} ->
          Logger.error(
            "deleting sandbox #{sandbox} failed: #{message}",
            meta ++ [sandbox: sandbox]
          )

          {:error, "deleting sandbox #{sandbox} failed: #{message}"}
      end
    end
  end

  # Nil once the sandbox is gone, whether or not it was there.
  defp delete_sandbox(atespace, sandbox) do
    case Bree.Substrate.delete_actor(atespace, sandbox) do
      {:ok, _} -> nil
      {:error, %Bree.Substrate.Error{code: :not_found}} -> nil
      {:error, %{message: message}} -> {sandbox, message}
      {:error, other} -> {sandbox, inspect(other)}
    end
  end

  @doc """
  Writes the egress policy of each of the organization's agents that has a
  sandbox again, after a grant to agents (ADR 0025) or the organization's
  network (ADR 0033) changed. Their gateway resolves values at each request,
  and the core checks the grant then too.
  """
  def refresh_egress(org_id) do
    Repo.with_org(org_id, fn ->
      Repo.all(
        from a in Agent,
          where:
            a.org_id == ^org_id and not is_nil(a.sandbox_name) and
              a.status not in ["failed", "deleted"]
      )
    end)
    |> Enum.each(&refresh_agent_egress/1)
  end

  @doc """
  Writes one agent's egress policy again. An environment request the ceiling
  no longer covers is left out, and said so on the activity feed: a running
  sandbox can't fail its build after the fact, but it mustn't keep the access.
  """
  def refresh_agent_egress(%Agent{sandbox_name: nil}), do: :ok

  def refresh_agent_egress(%Agent{} = agent) do
    Repo.with_org(agent.org_id, fn ->
      org = Repo.get!(Organization, agent.org_id)
      repo = Bree.Agents.Provisioner.repository(agent)

      result =
        with {:ok, _kind, composed} <- Bree.Agents.Provisioner.policy(agent, repo, strict: false),
             {:ok, _} <-
               Bree.Substrate.put_egress_policy(org.atespace, agent.sandbox_name, composed.rules) do
          {:ok, composed}
        end

      case result do
        {:ok, %{refused: []}} ->
          :ok

        {:ok, %{refused: refused}} ->
          hosts = Enum.map(refused, &(&1.host || &1.path))

          Logger.warning("left environment requests out of an agent's egress policy",
            agent_id: agent.id,
            org_id: agent.org_id,
            hosts: hosts
          )

          Bree.Activity.publish(agent.org_id, "network.refused", %{
            agent_id: agent.id,
            sandbox: agent.sandbox_name,
            environment: hd(refused).environment,
            hosts: hosts
          })

        error ->
          Logger.error("couldn't update an agent's egress policy: #{inspect(error)}",
            agent_id: agent.id,
            org_id: agent.org_id
          )
      end
    end)

    :ok
  end
end
