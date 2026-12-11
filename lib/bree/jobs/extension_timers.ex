defmodule Bree.Jobs.ExtensionTimers do
  @moduledoc """
  Fires an organization's due extension timers (ADR 0030): scheduled for each
  timer's time, and swept every minute in case one was missed.
  """
  use Oban.Worker,
    queue: :extensions,
    max_attempts: 10,
    unique: [
      period: :infinity,
      keys: [:org_id, :at],
      states: [:available, :scheduled, :retryable]
    ]

  def at(org_id, %DateTime{} = at) do
    second = DateTime.truncate(at, :second)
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
    Enum.each(Bree.Extensions.Timers.due_orgs(), &Bree.Extensions.Timers.fire_due/1)
    Bree.Extensions.Retention.prune()
    :ok
  end

  def perform(%Oban.Job{args: %{"org_id" => org_id}}) do
    Bree.Extensions.Timers.fire_due(org_id)
    :ok
  end
end
