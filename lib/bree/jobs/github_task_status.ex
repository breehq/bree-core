defmodule Bree.Jobs.GitHubTaskStatus do
  @moduledoc """
  Brings a task's status comment on its conversation's issue or pull request
  up to date (ADR 0036). Enqueued a few seconds out and one waiting per
  task, so the comment is edited at most once every few seconds and shows
  the task as it is then.
  """
  use Oban.Worker,
    queue: :events,
    max_attempts: 5,
    unique: [period: :infinity, keys: [:task_id], states: [:available, :scheduled]]

  alias Bree.{Jobs, Repo}
  alias Bree.GitHub.{Lock, Posting, Thread, Threads}
  alias Bree.Tasks.Task

  def for(%Task{} = task),
    do: new(%{org_id: task.org_id, task_id: task.id}, schedule_in: delay_s())

  @impl true
  def perform(%Oban.Job{args: %{"task_id" => id}} = job) do
    Jobs.in_org(job, fn ->
      with %Task{conversation_id: c} = task when is_binary(c) <- Repo.get(Task, id),
           %Thread{} = thread <- Threads.for_conversation(c) do
        Lock.with_thread(thread.org_id, thread.repository_id, thread.number, fn ->
          Posting.task_status(Repo.reload!(task), thread)
        end)
      else
        _ -> :ok
      end
    end)
  end

  defp delay_s,
    do:
      Application.get_env(:bree, Bree.GitHub.Posting, [])
      |> Keyword.get(:card_ms, 3_000)
      |> div(1000)
end
