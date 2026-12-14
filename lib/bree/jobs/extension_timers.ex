defmodule Bree.Jobs.ExtensionTimers do
  @moduledoc """
  Fires an organization's due extension timers (ADR 0030): scheduled for each
  timer's time, and swept every minute in case one was missed.
  """
  require Logger

  use Oban.Worker,
    queue: :extension_routing,
    max_attempts: 10,
    unique: [
      period: :infinity,
      keys: [:org_id, :at],
      states: [:available, :scheduled, :retryable]
    ]

  def at(org_id, %DateTime{} = at) do
    # Rounded up: run at or after the timer's time, never just before it.
    second = at |> DateTime.add(999_999, :microsecond) |> DateTime.truncate(:second)
    new(%{org_id: org_id, at: DateTime.to_iso8601(second)}, scheduled_at: real_time(second))
  end

  def sweep, do: new(%{sweep: true})

  # Bree.Clock may run ahead of real time in tests; Oban schedules on real time.
  defp real_time(at) do
    offset = DateTime.diff(Bree.Clock.now(), DateTime.utc_now(), :millisecond)
    DateTime.add(at, -offset, :millisecond)
  end

  @impl true
  def perform(%Oban.Job{args: %{"sweep" => true}}) do
    for org_id <- Bree.Extensions.Timers.due_orgs(),
        do: isolated(fn -> Bree.Extensions.Timers.fire_due(org_id) end, org_id)

    isolated(&Bree.Extensions.Deliveries.sweep/0, nil)
    isolated(&Bree.Extensions.AgentRuns.reap/0, nil)
    isolated(&Bree.Extensions.Idle.sweep/0, nil)
    isolated(&Bree.Extensions.Limits.check/0, nil)
    isolated(&Bree.Extensions.Retention.prune/0, nil)
    isolated(&Bree.Extensions.Hosting.sweep/0, nil)
    :ok
  end

  def perform(%Oban.Job{args: %{"org_id" => org_id}}) do
    Bree.Extensions.Timers.fire_due(org_id)
    :ok
  end

  # One organization's failure doesn't stop the sweep for the others.
  defp isolated(fun, org_id) do
    fun.()
  rescue
    e -> Logger.error("extension sweep failed: " <> Exception.message(e), org_id: org_id)
  end
end
