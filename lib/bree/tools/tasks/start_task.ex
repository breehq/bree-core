defmodule Bree.Tools.Tasks.StartTask do
  @moduledoc false
  @behaviour Bree.Tools.Tool
  alias Bree.Tools.Tasks, as: T

  @impl true
  def name, do: "start_task"

  @impl true
  def description,
    do:
      "Task start: a task agent works in a workspace of one repository and reports back. " <>
        "The task agent sees only `instructions`, so make them complete. When open tasks " <>
        "could continue the work (this conversation's tasks in the repository, and tasks on " <>
        "the branch), nothing starts and they're returned. Then choose: when the request " <>
        "carries on one's work (the same change, its follow-ups, or work that builds on what " <>
        "it found or changed), send it to that task with message_task, so its agent keeps " <>
        "its context; when it's separate work, call again with `new: true`. Returns the " <>
        "task's id."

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
          "description" =>
            "Start a new task even though open tasks could continue the work: only for " <>
              "separate work"
        }
      },
      "required" => ["title", "instructions", "repository"]
    }

  @impl true
  def catalog,
    do: %{
      section: :tasks,
      when: "When the work needs a repository: code, files, commands or tests.",
      keywords: ["code", "change", "fix", "implement", "delegate", "run tests", "pull request"],
      needs: [:repository],
      always_load: true,
      cli: ["bree tasks start"],
      api: ["POST /api/v0/tasks"]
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
               "open tasks could continue this work: those this conversation started in " <>
                 "the repository, and those on the branch. If the request carries on one's " <>
                 "work, send it with message_task; if it's separate work, call start_task " <>
                 "again with new: true",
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
