defmodule Bree.Jobs.ExtensionDeliver do
  @moduledoc "Runs an actor's pending deliveries (ADR 0030). One waits while another holds the actor's lease."
  use Oban.Worker,
    queue: :extensions,
    max_attempts: 50,
    unique: [period: :infinity, keys: [:actor_id], states: [:available, :scheduled, :retryable]]

  def for(org_id, actor_id), do: new(%{org_id: org_id, actor_id: actor_id})

  def for(org_id, actor_id, %DateTime{} = at),
    do:
      new(%{org_id: org_id, actor_id: actor_id},
        scheduled_at: at,
        replace: [scheduled: [:scheduled_at]]
      )

  @impl true
  def perform(%Oban.Job{args: %{"org_id" => org_id, "actor_id" => actor_id}}),
    do: Bree.Extensions.Deliveries.run(org_id, actor_id)
end
