defmodule Bree.Jobs.ExtensionDeploy do
  @moduledoc "Deploys a ready build of the organization's extensions repository (ADR 0030). One per build."
  use Oban.Worker,
    queue: :extension_routing,
    max_attempts: 3,
    unique: [
      period: :infinity,
      keys: [:build_id],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  alias Bree.Jobs

  def for(build), do: new(%{org_id: build.org_id, build_id: build.id})

  @impl true
  def perform(%Oban.Job{args: %{"org_id" => org_id, "build_id" => id}} = job),
    do: Jobs.in_org(job, fn -> Bree.Extensions.Hosting.deploy(org_id, id) end)
end
