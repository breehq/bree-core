defmodule Bree.Tools.Environments.RunInEnvironment do
  @moduledoc false
  @behaviour Bree.Tools.Tool
  alias Bree.Tools.Environments, as: E

  @max_minutes 30

  @impl true
  def name, do: "run_in_environment"

  @impl true
  def description,
    do:
      "Runs a shell command in a throwaway sandbox of a ready build, holding a copy of your workspace: the " <>
        "repository, every tracked file as it is, and the paths in carry. Returns at once; the core messages you " <>
        "the exit code and output. Use it to try a new environment, such as running the tests, before moving into it."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "build_id" => %{"type" => "string"},
        "command" => %{"type" => "string"},
        "carry" => %{"type" => "array", "items" => %{"type" => "string"}},
        "timeout_minutes" => %{"type" => "integer", "minimum" => 1, "maximum" => @max_minutes}
      },
      "required" => ["build_id", "command"]
    }

  @impl true
  def agents, do: [:task]

  @impl true
  def call(ctx, %{"build_id" => id, "command" => command} = args) when is_binary(command) do
    minutes = min(max(args["timeout_minutes"] || 10, 1), @max_minutes)

    with {:ok, task, principal} <- E.task_and_principal(ctx),
         {:ok, carry} <- E.carry(args),
         {:ok, build} <- Bree.Workspaces.trial(task, principal, id, command, carry, minutes * 60) do
      {:ok, "Running in a sandbox of build #{build.id}. The core will message you the outcome."}
    end
  end

  def call(_ctx, _args), do: {:error, "build_id and command are required"}
end
