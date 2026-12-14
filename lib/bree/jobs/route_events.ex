defmodule Bree.Jobs.RouteEvents do
  @moduledoc "Routes an organization's new events to its extensions' workflow instances (ADR 0030)."
  use Oban.Worker,
    queue: :extension_routing,
    max_attempts: 20,
    unique: [period: :infinity, keys: [:org_id], states: [:available, :scheduled, :retryable]]

  def for(org_id), do: new(%{org_id: org_id})

  @impl true
  def perform(%Oban.Job{args: %{"org_id" => org_id}}), do: Bree.Extensions.Router.route(org_id)
end
