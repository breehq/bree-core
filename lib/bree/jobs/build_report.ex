defmodule Bree.Jobs.BuildReport do
  @moduledoc """
  Tells a task's agent how the build it asked for ended (ADR 0022), as the
  person it was acting for when it asked. One per build, owed from the
  moment the build ends.
  """
  use Oban.Worker,
    queue: :events,
    max_attempts: 10,
    unique: [period: :infinity, keys: [:build_id]]

  alias Bree.{Agents, Builds, Jobs, Repo, Tasks, Workspaces}
  alias Bree.Accounts.Principal
  alias Bree.Builds.Build

  def for(%Build{} = build), do: new(%{org_id: build.org_id, build_id: build.id})

  @impl true
  def perform(%Oban.Job{args: %{"org_id" => org_id, "build_id" => id}} = job) do
    Jobs.in_org(job, fn ->
      with %Build{task_id: task_id} = build when is_binary(task_id) <- Builds.get(org_id, id),
           %Tasks.Task{} = task <- Repo.get(Tasks.Task, task_id) do
        {:ok, _} =
          Agents.send_message(
            Tasks.agent!(task),
            Repo.get!(Principal, build.principal_id),
            Workspaces.build_outcome(build),
            "core",
            key: "build-ended:" <> build.id
          )
      end

      :ok
    end)
  end
end
