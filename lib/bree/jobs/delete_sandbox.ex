defmodule Bree.Jobs.DeleteSandbox do
  @moduledoc """
  Deletes the sandbox of a task that expired or was cancelled (ADR 0032),
  once its agent has nothing in flight and no coordinator runs it. One per
  agent; the task sweep enqueues it again until it's done.
  """
  use Oban.Worker,
    queue: :provisioning,
    max_attempts: 3,
    unique: [
      period: :infinity,
      keys: [:agent_id],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  require Logger
  alias Bree.{Agents, Jobs, Repo}
  alias Bree.Accounts.Principal
  alias Bree.Agents.Agent
  alias Bree.Tasks.Task

  def for(%Task{} = task),
    do: new(%{org_id: task.org_id, task_id: task.id, agent_id: task.agent_id})

  @impl true
  def perform(%Oban.Job{args: %{"org_id" => org_id, "task_id" => id}} = job) do
    Jobs.in_org(job, fn ->
      task = Repo.get_by!(Task, id: id, org_id: org_id)

      if task.status in Task.ended() do
        bree = Repo.get_by!(Principal, org_id: org_id, kind: "bree")
        agent = Repo.get!(Agent, task.agent_id)

        case Agents.delete_sandbox(agent, bree, "task #{task.status}") do
          :ok ->
            :ok

          :busy ->
            Logger.info("the task's agent is busy; its sandbox is deleted later",
              org_id: org_id,
              task_id: task.id,
              agent_id: agent.id
            )

          {:error, message} ->
            {:error, message}
        end
      else
        {:cancel, "task #{task.id} is #{task.status}; its sandbox stays"}
      end
    end)
  end
end
