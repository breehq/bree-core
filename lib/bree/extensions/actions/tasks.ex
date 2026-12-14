defmodule Bree.Extensions.Actions.Tasks do
  @moduledoc """
  Tasks for extensions: start them as the extension (ADR 0030), steer, stop
  and read the ones it started. A task an extension starts is remembered as
  its origin, with the provenance tools it offered, so the task's own events
  and tool calls find their way back to the workflow instance.
  """

  import Ecto.Query
  alias Bree.{Repo, Tasks}
  alias Bree.Tasks.Task
  alias Bree.Extensions.Actions.Origins

  def call(ctx, "tasks.start", args, seq), do: start(ctx, args, seq)
  def call(ctx, "tasks.get", args, _seq), do: with_task(ctx, args, :read, &{:ok, view(&1)})

  def call(ctx, "tasks.message", %{"text" => text} = args, seq)
      when is_binary(text) and text != "" do
    with_task(ctx, args, :own, fn task ->
      key = "ext:#{ctx.delivery_id}:#{seq}"

      case Tasks.message(task, ctx.principal, text, "extension", nil, key) do
        {:ok, _} ->
          {:ok, %{"task" => view(Repo.get!(Task, task.id))}}

        {:error, :cancelled} ->
          {:error, "conflict", "the task was cancelled"}

        {:error, {:expired, t}} ->
          {:error, "conflict", Tasks.expired_notice(t), %{"task" => view(t)}}

        {:error, e} ->
          {:error, "failed", inspect(e)}
      end
    end)
  end

  def call(_ctx, "tasks.message", _args, _seq),
    do: {:error, "invalid", "message needs task_id and text"}

  def call(ctx, "tasks.stop", args, _seq) do
    with_task(ctx, args, :own, fn task ->
      case Tasks.stop(task, ctx.principal) do
        {:error, e} -> {:error, "failed", inspect(e)}
        _ -> {:ok, %{}}
      end
    end)
  end

  def call(ctx, "tasks.cancel", args, _seq) do
    with_task(ctx, args, :own, fn task ->
      {:ok, _} = Tasks.cancel(task, ctx.principal)
      {:ok, %{}}
    end)
  end

  def call(_ctx, action, _args, _seq), do: {:error, "invalid", "#{action} isn't an action"}

  defp start(ctx, args, seq) do
    perms = ctx.version.permissions
    repo_path = args["repository"]
    tools = args["tools"] || []
    declared = Enum.map(ctx.version.manifest["tools"], & &1["name"])

    cond do
      not perms["tasks"]["start"] ->
        {:error, "denied", "the extension wasn't granted tasks.start"}

      not is_binary(repo_path) ->
        {:error, "invalid", "start needs a repository"}

      perms["repositories"] != "all" and repo_path not in perms["repositories"] ->
        {:error, "denied", "#{repo_path} isn't among the extension's repositories"}

      not (is_binary(args["instructions"]) and args["instructions"] != "") ->
        {:error, "invalid", "start needs instructions"}

      not (is_list(tools) and Enum.all?(tools, &(&1 in declared))) ->
        {:error, "invalid",
         "tools must be among the extension's own tools: #{Enum.join(declared, ", ")}"}

      ctx.hops >= Bree.Extensions.Actions.max_hops() ->
        {:error, "limited",
         "this event is #{ctx.hops} steps from anything a person did; no more tasks start from it"}

      true ->
        attrs = %{
          repository: repo_path,
          title: String.slice(args["title"] || "", 0, 200) |> blank(),
          intent: args["instructions"],
          base: args["base"],
          pull_request: args["pull_request"],
          environment: args["environment"],
          new: args["new"] != false
        }

        case Bree.Extensions.Budget.take(ctx, "tasks", perms["tasks"]["max_concurrent"], fn ->
               running(ctx)
             end) do
          :limited ->
            {:error, "limited",
             "the extension already has #{perms["tasks"]["max_concurrent"]} tasks running",
             %{"retry_after" => 60}}

          {:ok, slot} ->
            try do
              started(ctx, attrs, tools, seq)
            after
              Bree.Extensions.Budget.free(ctx, "tasks", slot)
            end
        end
    end
  end

  defp started(ctx, attrs, tools, seq) do
    origin = %{
      extension_id: ctx.extension.id,
      workflow_instance_id: ctx.instance.id,
      tools: tools,
      event_id: ctx.event_id,
      hops: ctx.hops + 1,
      call: "#{ctx.delivery_id}:#{seq}"
    }

    case Tasks.start(ctx.on_behalf_of || ctx.principal, attrs, extension_origin: origin) do
      {:ok, task} ->
        {:ok, %{"task" => view(task)}}

      {:error, {:existing, tasks}} ->
        {:error, "conflict", "open tasks could continue this work",
         %{"tasks" => Enum.map(tasks, &view/1)}}

      {:error, %Ecto.Changeset{} = cs} ->
        {:error, "invalid", inspect(cs.errors)}

      {:error, message} when is_binary(message) ->
        {:error, "failed", message}

      {:error, other} ->
        {:error, "failed", inspect(other)}
    end
  end

  @doc """
  The task an earlier attempt's `tasks.start` at this position started, when
  it got that far before the core lost the answer.
  """
  def recover(ctx, seq) do
    ref =
      Repo.one(
        from o in "extension_origins",
          where:
            o.org_id == type(^ctx.org_id, :binary_id) and o.kind == "task_call" and
              like(o.ref, ^"#{ctx.delivery_id}:#{seq}=%"),
          select: o.ref
      )

    case ref && Repo.get(Task, ref |> String.split("=") |> List.last()) do
      %Task{} = task -> {:ok, %{"task" => view(task)}}
      _ -> nil
    end
  end

  defp running(ctx) do
    Repo.one(
      from t in Task,
        join: o in "extension_origins",
        on: o.kind == "task" and o.ref == type(t.id, :string),
        where: o.extension_id == type(^ctx.extension.id, :binary_id) and t.status == "working",
        select: count(t.id)
    )
  end

  defp with_task(ctx, %{"task_id" => id}, mode, fun) when is_binary(id) do
    case Tasks.get(ctx.org_id, id) do
      {:ok, task} ->
        own? =
          Origins.find(ctx.org_id, "task", task.id)
          |> then(&(&1 && &1.extension_id == ctx.extension.id))

        cond do
          own? -> fun.(task)
          mode == :read and readable?(ctx, task) -> fun.(task)
          true -> {:error, "denied", "the task wasn't started by this extension"}
        end

      {:error, :not_found} ->
        {:error, "not_found", "no task #{id}"}
    end
  end

  defp with_task(_ctx, _args, _mode, _fun), do: {:error, "invalid", "task_id is required"}

  defp readable?(ctx, task) do
    repo = Repo.get(Bree.Git.Repository, task.repository_id)
    perms = ctx.version.permissions["repositories"]
    repo && (perms == "all" or repo.path in perms)
  end

  @doc "A task as extensions see it."
  def view(%Task{} = t) do
    repo = t.repository_id && Repo.get(Bree.Git.Repository, t.repository_id)

    %{
      "id" => t.id,
      "title" => t.title,
      "status" => t.status,
      "repository" => repo && repo.path,
      "branch" => t.branch,
      "pull_request" => t.pull_request,
      "pull_request_url" => t.pull_request_url,
      "result" => t.result && String.slice(t.result, -min(String.length(t.result), 4000), 4000)
    }
  end

  defp blank(""), do: nil
  defp blank(v), do: v
end
