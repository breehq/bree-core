defmodule Bree.Extensions.AgentRuns do
  @moduledoc """
  `agents.run`: short-lived agents for judgments (ADR 0030). A run is an
  agent of kind `run`: it starts from the organization's runtime, with a
  read-only clone of a repository at a commit when asked, gets its
  instructions and context as its first message, and answers once by
  calling `respond` with JSON matching the run's schema. The answer, or the
  run's failure, comes back to the workflow instance that asked as an `agent_run`
  delivery. A run counts against its extension's budget.
  """

  require Logger
  import Ecto.Query
  alias Bree.{Agents, Audit, Git, Repo}
  alias Bree.Agents.Agent
  alias Bree.Extensions.{Deliveries, Router}
  alias Bree.Extensions.Actions.Origins

  @name ~r/^[a-z][a-z0-9_]{0,39}$/
  @max_context 100_000

  def start(ctx, args, seq) do
    perms = ctx.version.permissions["agents"]
    declared = Enum.map(ctx.version.manifest["tools"], & &1["name"])
    tools = args["tools"] || []
    name = args["name"] || "run"

    with :ok <- check(perms["run"], "denied", "the extension wasn't granted agents.run"),
         :ok <-
           check(
             is_binary(name) and Regex.match?(@name, name),
             "invalid",
             "name is lowercase letters, digits and underscores"
           ),
         :ok <-
           check(
             is_binary(args["instructions"]) and args["instructions"] != "",
             "invalid",
             "run needs instructions"
           ),
         :ok <-
           check(
             Bree.JSONSchema.valid_schema?(args["answer_schema"]) and
               args["answer_schema"]["type"] == "object",
             "invalid",
             "answer_schema is a JSON Schema object"
           ),
         :ok <-
           check(
             is_list(tools) and Enum.all?(tools, &(&1 in declared)),
             "invalid",
             "tools must be among the extension's own"
           ),
         :ok <-
           check(
             byte_size(Jason.encode!(args["context"] || "")) <= @max_context,
             "invalid",
             "context is at most #{@max_context} bytes"
           ),
         :ok <-
           check(
             ctx.hops < Bree.Extensions.Actions.max_hops(),
             "limited",
             "this event is #{ctx.hops} steps from anything a person did"
           ),
         :ok <- budget(ctx, perms),
         {:ok, checkout} <- checkout(ctx, args) do
      if args["supersede"] == true, do: supersede(ctx, name)

      case Bree.Extensions.Budget.take(ctx, "agents", perms["max_concurrent"], fn ->
             running(ctx)
           end) do
        :limited ->
          {:error, "limited",
           "the extension already has #{perms["max_concurrent"]} agents running",
           %{"retry_after" => 30}}

        {:ok, slot} ->
          try do
            launch(ctx, args, seq, name, tools, checkout)
          after
            Bree.Extensions.Budget.free(ctx, "agents", slot)
          end
      end
    end
  end

  defp budget(ctx, perms) do
    since = DateTime.add(DateTime.utc_now(), -86_400, :second)

    today =
      Repo.aggregate(
        from(r in "extension_agent_runs",
          where: r.extension_id == type(^ctx.extension.id, :binary_id) and r.inserted_at > ^since
        ),
        :count
      )

    cond do
      today >= perms["per_day"] ->
        {:error, "limited", "the extension ran #{today} agents in the last day, its limit",
         %{"retry_after" => 3600}}

      true ->
        :ok
    end
  end

  defp running(ctx) do
    Repo.aggregate(
      from(r in "extension_agent_runs",
        where: r.extension_id == type(^ctx.extension.id, :binary_id) and r.status == "running"
      ),
      :count
    )
  end

  defp checkout(_ctx, %{"repository" => nil}), do: {:ok, nil}
  defp checkout(_ctx, args) when not is_map_key(args, "repository"), do: {:ok, nil}

  defp checkout(ctx, %{"repository" => path} = args) when is_binary(path) do
    repos = ctx.version.permissions["repositories"]

    with :ok <-
           check(
             ctx.version.permissions["github"]["contents"] == "read",
             "denied",
             "a checkout needs the github contents: read permission"
           ),
         :ok <-
           check(
             repos == "all" or path in repos,
             "denied",
             "#{path} isn't among the extension's repositories"
           ),
         {:ok, repo} <- repository(ctx, path),
         {:ok, fetched} <- fetch(repo, args["ref"]) do
      {:ok, %{repository_id: repo.id, ref: fetched.ref, commit: fetched.commit}}
    end
  end

  defp checkout(_ctx, _), do: {:error, "invalid", "repository is owner/name"}

  defp repository(ctx, path) do
    case Git.get_repository(ctx.org_id, path) do
      {:ok, repo} -> {:ok, repo}
      _ -> {:error, "not_found", "#{path} isn't connected to Bree"}
    end
  end

  defp fetch(repo, ref) do
    case Git.fetch(repo, ref) do
      {:ok, fetched} -> {:ok, fetched}
      {:error, %{message: m}} -> {:error, "failed", "couldn't fetch #{repo.path}: #{m}"}
      {:error, m} when is_binary(m) -> {:error, "failed", m}
      {:error, e} -> {:error, "failed", "couldn't fetch #{repo.path}: #{inspect(e)}"}
    end
  end

  defp launch(ctx, args, seq, name, tools, checkout) do
    org = Repo.get!(Bree.Accounts.Organization, ctx.org_id)
    id = UUIDv7.generate()

    {:ok, agent} =
      Repo.transact(fn -> {:ok, record(ctx, args, seq, name, tools, checkout, org, id)} end)

    Bree.Activity.publish(ctx.org_id, "extension.agent_run", %{
      extension: ctx.extension.name,
      workflow_instance_key: ctx.instance.key,
      name: name,
      run_id: id,
      agent_id: agent.id
    })

    {:ok, %{"run_id" => id, "agent_id" => agent.id}}
  end

  # The agent, the run, its origin and its first message commit together.
  defp record(ctx, args, seq, name, tools, checkout, org, id) do
    agent =
      Agents.create_agent!(org, nil, "run",
        model: if(is_binary(args["model"]), do: args["model"])
      )

    now = DateTime.utc_now()

    Repo.insert_all("extension_agent_runs", [
      %{
        id: Ecto.UUID.dump!(id),
        org_id: Ecto.UUID.dump!(ctx.org_id),
        extension_id: Ecto.UUID.dump!(ctx.extension.id),
        workflow_instance_id: Ecto.UUID.dump!(ctx.instance.id),
        name: name,
        agent_id: Ecto.UUID.dump!(agent.id),
        status: "running",
        request: %{
          "instructions" => args["instructions"],
          "context" => args["context"],
          "answer_schema" => args["answer_schema"],
          "tools" => tools,
          "repository_id" => checkout && checkout.repository_id,
          "ref" => checkout && checkout.ref,
          "commit" => checkout && checkout.commit,
          "delivery" => ctx.delivery_id,
          "seq" => seq
        },
        inserted_at: now,
        updated_at: now
      }
    ])

    Origins.record(ctx, "agent", agent.id, tools)

    {:ok, _} =
      Agents.send_message(agent, ctx.principal, first_message(args), "extension",
        key: "run:" <> id
      )

    Audit.record!(ctx.org_id, "extension.agent_run",
      principal_id: ctx.principal.id,
      agent_id: agent.id,
      subject: ctx.instance,
      data: %{extension: ctx.extension.name, name: name, run_id: id}
    )

    agent
  end

  defp first_message(args) do
    context =
      case args["context"] do
        nil -> ""
        c when is_binary(c) -> "\n\n## Context\n\n" <> c
        c -> "\n\n## Context\n\n```json\n" <> Jason.encode!(c, pretty: true) <> "\n```"
      end

    args["instructions"] <>
      context <>
      "\n\n## Your answer\n\nWhen you've decided, call `respond` once with `answer` matching this JSON Schema:\n\n```json\n" <>
      Jason.encode!(args["answer_schema"], pretty: true) <> "\n```"
  end

  # Earlier runs of the same name for the same workflow instance stop; their answers would be stale.
  defp supersede(ctx, name) do
    for {id, agent_id} <-
          Repo.all(
            from r in "extension_agent_runs",
              where:
                r.workflow_instance_id == type(^ctx.instance.id, :binary_id) and r.name == ^name and
                  r.status == "running",
              select: {type(r.id, :binary_id), type(r.agent_id, :binary_id)}
          ) do
      finish(id, "superseded", nil, "a later run of the same name superseded it")
      stop(agent_id)
    end
  end

  @doc "The run an agent of kind `run` is answering."
  def for_agent(agent_id) do
    Repo.one(
      from r in "extension_agent_runs",
        where: r.agent_id == type(^agent_id, :binary_id),
        select: %{
          id: type(r.id, :binary_id),
          org_id: type(r.org_id, :binary_id),
          extension_id: type(r.extension_id, :binary_id),
          workflow_instance_id: type(r.workflow_instance_id, :binary_id),
          name: r.name,
          status: r.status,
          request: r.request
        }
    )
  end

  @doc "Records a run's answer and delivers it to the workflow instance that asked. Once."
  def answer(%Agent{} = agent, answer) do
    with %{} = run <- for_agent(agent.id) || {:error, "this agent isn't answering a run"},
         :ok <-
           if(run.status == "running",
             do: :ok,
             else: {:error, "this run is #{run.status}; it takes no more answers"}
           ),
         :ok <- Bree.JSONSchema.validate(run.request["answer_schema"], answer) do
      Repo.transact(fn ->
        if finish(run.id, "answered", answer, nil) == 1 do
          deliver(run, "agent_run.answered", %{
            "run_id" => run.id,
            "name" => run.name,
            "answer" => answer
          })

          Deliveries.wake_id(run.org_id, run.workflow_instance_id)
        end

        {:ok, :ok}
      end)

      :ok
    end
  end

  @doc "A run's agent finished its turn: a run that never answered has failed."
  def run_ended(%Agent{kind: "run"} = agent, run_row) do
    case for_agent(agent.id) do
      %{status: "running"} = run ->
        reason =
          case run_row do
            %{status: "failed", error: e} when is_binary(e) -> "the agent failed: #{e}"
            _ -> "the agent finished without calling respond"
          end

        fail(run, reason)

      _ ->
        :ok
    end
  end

  def run_ended(_agent, _run), do: :ok

  @doc "A run that can't go on: the workflow instance hears why."
  def fail(run, reason) do
    Repo.with_org(run.org_id, fn ->
      Repo.transact(fn ->
        if finish(run.id, "failed", nil, reason) == 1 do
          deliver(run, "agent_run.failed", %{
            "run_id" => run.id,
            "name" => run.name,
            "error" => reason
          })

          Deliveries.wake_id(run.org_id, run.workflow_instance_id)
        end

        {:ok, :ok}
      end)
    end)

    :ok
  end

  @stale_after_s 7200

  @doc """
  Fails runs that can't answer any more: their agent failed to set up, or
  they've run longer than two hours. Their workflow instances hear why.
  """
  def reap do
    cutoff = DateTime.add(DateTime.utc_now(), -@stale_after_s, :second)

    Repo.system(fn ->
      Repo.all(
        from r in "extension_agent_runs",
          left_join: a in Agent,
          on: a.id == type(r.agent_id, :binary_id),
          where: r.status == "running" and (r.inserted_at < ^cutoff or a.status == "failed"),
          select: %{
            id: type(r.id, :binary_id),
            org_id: type(r.org_id, :binary_id),
            extension_id: type(r.extension_id, :binary_id),
            workflow_instance_id: type(r.workflow_instance_id, :binary_id),
            name: r.name,
            agent_failed: a.status == "failed",
            error: a.last_error
          },
          limit: 500
      )
    end)
    |> Enum.each(fn run ->
      reason =
        if run.agent_failed,
          do: "the agent couldn't start: #{run.error}",
          else: "the agent didn't answer within #{div(@stale_after_s, 60)} minutes"

      fail(run, reason)
    end)
  end

  defp finish(id, status, answer, error) do
    {n, _} =
      Repo.update_all(
        from(r in "extension_agent_runs",
          where: r.id == type(^id, :binary_id) and r.status == "running"
        ),
        set: [status: status, answer: answer, error: error, updated_at: DateTime.utc_now()]
      )

    n
  end

  defp deliver(run, type, payload) do
    Router.insert_delivery(
      %{id: run.workflow_instance_id, org_id: run.org_id, extension_id: run.extension_id},
      %{
        kind: "agent_run",
        dedupe: "run:#{run.id}",
        payload: %{"event" => Bree.Events.synthetic("bree", type, payload)}
      }
    )
  end

  defp stop(agent_id) do
    case Repo.get(Agent, agent_id) do
      %Agent{} = agent ->
        bree = Repo.get_by(Bree.Accounts.Principal, org_id: agent.org_id, kind: "bree")
        if bree, do: Agents.stop(agent, bree)
        :ok

      nil ->
        :ok
    end
  rescue
    e ->
      Logger.warning("stopping a run's agent failed: #{Exception.message(e)}")
      :ok
  end

  @doc "The checkout a run's agent starts with, or nil."
  def checkout_for(%Agent{kind: "run", id: id}) do
    case for_agent(id) do
      %{request: %{"repository_id" => rid, "ref" => ref, "commit" => commit}}
      when is_binary(rid) ->
        {Repo.get!(Bree.Git.Repository, rid), %{ref: ref, commit: commit}}

      _ ->
        nil
    end
  end

  defp check(true, _, _), do: :ok
  defp check(_, code, m), do: {:error, code, m}
end
