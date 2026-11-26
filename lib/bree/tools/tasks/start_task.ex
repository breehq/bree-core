defmodule Bree.Tools.Tasks.StartTask do
  @moduledoc false
  @behaviour Bree.Tools.Tool
  alias Bree.Tools.Tasks, as: T

  @impl true
  def name, do: "start_task"

  @impl true
  def description,
    do:
      "Starts a task: a task agent in its own workspace does the work and reports back. " <>
        "The task agent sees only `instructions`, so make them complete. The workspace is an " <>
        "instance of one of the organization's environments: name it in `environment` when " <>
        "there are several (see list_environments). Returns the task's id."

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
        "environment" => %{
          "type" => "string",
          "description" =>
            "The environment to work in; optional when the organization has only one"
        }
      },
      "required" => ["title", "instructions"]
    }

  @impl true
  def available?(agent), do: T.front?(agent)

  @impl true
  def call(ctx, %{"title" => title, "instructions" => instructions} = args) do
    with {:ok, principal} <- T.principal(ctx) do
      attrs = %{title: title, intent: instructions, environment: args["environment"]}

      case Bree.Tasks.start(ctx.agent, principal, attrs) do
        {:ok, task} -> {:ok, %{task_id: task.id, title: task.title, status: task.status}}
        {:error, message} when is_binary(message) -> {:error, message}
        {:error, e} -> {:error, "invalid task: " <> T.errors(e)}
      end
    end
  end
end
