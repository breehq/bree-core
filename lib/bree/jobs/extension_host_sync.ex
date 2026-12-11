defmodule Bree.Jobs.ExtensionHostSync do
  @moduledoc "Records the extensions repository's head when an owner configures it, and builds it (ADR 0030)."
  use Oban.Worker, queue: :extension_routing, max_attempts: 5

  alias Bree.{Jobs, Repo}

  def for(host), do: new(%{org_id: host.org_id, host_id: host.id})

  @impl true
  def perform(%Oban.Job{args: %{"host_id" => id}} = job) do
    Jobs.in_org(job, fn ->
      case Repo.get(Bree.Extensions.Host, id) do
        nil -> :ok
        host -> Bree.Extensions.Hosting.sync(host)
      end
    end)
  end
end
