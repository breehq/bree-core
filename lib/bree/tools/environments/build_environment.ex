defmodule Bree.Tools.Environments.BuildEnvironment do
  @moduledoc false
  @behaviour Bree.Tools.Tool
  alias Bree.Tools.Environments, as: E

  @impl true
  def name, do: "build_environment"

  @impl true
  def description,
    do:
      "Environment build: builds an environment from your workspace as it is: every file git tracks, with uncommitted changes; " <>
        "nothing is committed or pushed. Returns at once with the build's id. When it isn't reused, the core " <>
        "messages you when it's ready or has failed. Name the environment when .bree/environments/ defines several. " <>
        "no_cache reruns every step instead of reusing results; rerun names steps to run again."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "environment" => %{"type" => "string"},
        "no_cache" => %{"type" => "boolean"},
        "rerun" => %{"type" => "array", "items" => %{"type" => "string"}}
      }
    }

  @impl true
  def catalog,
    do: %{
      section: :environments,
      when: "When your sandbox lacks a tool, package or service: build an environment with it.",
      keywords: [
        "environment",
        "install",
        "dependencies",
        "packages",
        "image",
        "toolchain",
        "services"
      ],
      cli: ["bree git repos build <owner/name>"],
      api: ["POST /api/v0/git/repositories/builds", "GET /api/v0/builds/:id"]
    }

  @impl true
  def agents, do: [:task]

  @impl true
  def call(ctx, args) do
    with {:ok, task, principal} <- E.task_and_principal(ctx),
         {:ok, build, how} <-
           Bree.Workspaces.build(task, principal, args["environment"],
             no_cache: args["no_cache"] == true,
             rerun: List.wrap(args["rerun"])
           ) do
      {:ok,
       %{
         build_id: build.id,
         environment: build.environment,
         status: build.status,
         note:
           case how do
             :reused -> "An identical build is ready; this one reuses it."
             :started -> "Building. The core will message you when it's done."
           end
       }}
    end
  end
end
