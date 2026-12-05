defmodule Bree.Jobs do
  @moduledoc """
  Work that's a job, not a conversation, runs on Oban (ADR 0028): it's
  enqueued in the transaction that records what caused it, and tried again
  until it's done.

  A job's arguments are ids, never content or secrets: Oban's tables belong
  to the install and aren't scoped to an organization. A job names its
  organization as `org_id` and works in that scope (`in_org/2`). Each job is
  unique by the ids of what it's about, so enqueueing it twice is harmless.
  """
  require Logger
  alias Bree.Repo

  @logged ~w(org_id agent_id run_id task_id build_id message_id delivery provider)

  @doc "Enqueues a job, in the caller's transaction when there is one."
  def enqueue(%Ecto.Changeset{} = job) do
    {:ok, job} = Oban.insert(job)
    job
  end

  @doc "Runs `fun` in the scope of the organization the job names."
  def in_org(%Oban.Job{args: %{"org_id" => org_id}}, fun), do: Repo.with_org(org_id, fun)

  @doc false
  def attach do
    :telemetry.attach(
      "bree-jobs-failures",
      [:oban, :job, :exception],
      &__MODULE__.failed/4,
      nil
    )
  end

  @doc false
  def failed(_event, _measurements, %{job: job} = meta, _config) do
    reason = Exception.format_banner(meta.kind, meta.reason, meta.stacktrace)

    again =
      if meta.state == :failure, do: "it will be tried again", else: "it won't be tried again"

    Logger.error(
      "job #{job.worker} failed on attempt #{job.attempt} of #{job.max_attempts}; #{again}: #{reason}",
      [job: job.id, worker: job.worker, queue: job.queue, attempt: job.attempt] ++
        for({key, value} <- job.args, key in @logged, do: {String.to_existing_atom(key), value})
    )
  end
end
