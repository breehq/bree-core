defmodule Bree.Jobs.ExtensionDeliver do
  @moduledoc "Runs a workflow instance's pending deliveries (ADR 0030). One waits while another holds the workflow instance's lease."
  use Oban.Worker,
    queue: :extensions,
    max_attempts: 50,
    unique: [
      period: :infinity,
      keys: [:workflow_instance_id],
      states: [:available, :scheduled, :retryable]
    ]

  def for(org_id, workflow_instance_id),
    do: new(%{org_id: org_id, workflow_instance_id: workflow_instance_id})

  def for(org_id, workflow_instance_id, %DateTime{} = at),
    do:
      new(%{org_id: org_id, workflow_instance_id: workflow_instance_id},
        scheduled_at: at,
        replace: [scheduled: [:scheduled_at]]
      )

  @impl true
  def perform(%Oban.Job{
        args: %{"org_id" => org_id, "workflow_instance_id" => workflow_instance_id}
      }),
      do: Bree.Extensions.Deliveries.run(org_id, workflow_instance_id)
end
