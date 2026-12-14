defmodule Bree.Jobs.ExtensionWorkerStart do
  @moduledoc "Starts the worker of an extension version Bree built (ADR 0030)."
  use Oban.Worker,
    queue: :extension_routing,
    max_attempts: 1,
    unique: [period: :infinity, keys: [:worker_id, :sandbox]]

  alias Bree.Jobs

  def for(worker),
    do: new(%{org_id: worker.org_id, worker_id: worker.id, sandbox: worker.sandbox_name})

  @impl true
  def perform(%Oban.Job{args: %{"org_id" => org_id, "worker_id" => id}} = job),
    do: Jobs.in_org(job, fn -> Bree.Extensions.Hosting.start_worker(org_id, id) end)
end
