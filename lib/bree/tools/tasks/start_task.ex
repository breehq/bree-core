defmodule Bree.Tools.Tasks.StartTask do
  @moduledoc false
  @behaviour Bree.Tools.Tool
  alias Bree.Tools.Tasks, as: T

  @impl true
  def name, do: "start_task"

  @impl true
  def description,
    do:
      "Starts a task: a task agent works in a workspace of one repository and reports back. " <>
        "The task agent sees only `instructions`, so make them complete. When tasks you can " <>
        "see already work on the branch, nothing starts and they're returned: continue one " <>
        "with message_task, or pass `new: true`. Returns the task's id."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "title" => %{"type" => "string", "description" => "A short title, a few words"},
        "instructions" => %{
          "type" => "string",
          "description" => "Everything the task agent needs to know"
        },
        "repository" => %{
          "type" => "string",
          "description" => "The repository to work in, owner/name (see list_repositories)"
        },
        "base" => %{
          "type" => "string",
          "description" => "The branch to start from; the default branch when left out"
        },
        "pull_request" => %{
          "type" => "integer",
          "description" => "A pull request whose branch to work on, instead of base"
        },
        "environment" => %{
          "type" => "string",
          "description" =>
            "The environment to work in, needed only when the repository defines several"
        },
        "new" => %{
          "type" => "boolean",
          "description" => "Start a new task even though tasks already work on the branch"
        }
      },
      "required" => ["title", "instructions", "repository"]
    }

  @impl true
  def agents, do: [:front]

  @impl true
  def call(ctx, %{"title" => title, "instructions" => instructions} = args) do
    with {:ok, principal} <- T.principal(ctx) do
      attrs = %{
        title: title,
        intent: instructions,
        repository: args["repository"],
        base: args["base"],
        pull_request: args["pull_request"],
        environment: args["environment"],
        new: args["new"] == true
      }

      case Bree.Tasks.start(principal, attrs,
             conversation_id: ctx.agent.conversation_id,
             agent: ctx.agent
           ) do
        {:ok, task} ->
          {:ok, %{task_id: task.id, title: task.title, status: task.status}}

        {:error, {:existing, tasks}} ->
          {:ok,
           %{
             started: false,
             reason:
               "tasks already work on this branch; continue one with message_task, " <>
                 "or start_task again with new: true",
             existing: Enum.map(tasks, &Bree.Tasks.summary(&1, ctx.agent.conversation_id))
           }}

        {:error, message} when is_binary(message) ->
          {:error, message}

        {:error, e} ->
          {:error, "invalid task: " <> T.errors(e)}
      end
    end
  end
end
