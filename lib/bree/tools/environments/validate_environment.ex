defmodule Bree.Tools.Environments.ValidateEnvironment do
  @moduledoc false
  @behaviour Bree.Tools.Tool
  alias Bree.Tools.Environments, as: E

  @impl true
  def name, do: "validate_environment"

  @impl true
  def description,
    do:
      "Environment validation: checks the environment definitions in your workspace's .bree/environments/ as they are now, without building. " <>
        "Without environment, checks all of them."

  @impl true
  def input_schema,
    do: %{"type" => "object", "properties" => %{"environment" => %{"type" => "string"}}}

  @impl true
  def catalog,
    do: %{
      section: :environments,
      when: "After editing .bree/environments/, before building.",
      keywords: ["environment", ".bree", "definition", "check", "lint", "yaml"],
      cli: ["bree environments validate"],
      api: ["POST /api/v0/environments/validate"]
    }

  @impl true
  def agents, do: [:task]

  @impl true
  def call(ctx, args) do
    with {:ok, task} <- E.task(ctx),
         {:ok, envs} <- Bree.Workspaces.validate(task, args["environment"]) do
      {:ok, %{environments: envs, valid: Enum.all?(envs, &(&1["problems"] == []))}}
    end
  end
end
