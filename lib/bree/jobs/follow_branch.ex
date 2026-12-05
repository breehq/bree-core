defmodule Bree.Jobs.FollowBranch do
  @moduledoc """
  After a default branch's build ended with pushes waiting behind it, reads
  the branch again and starts its next refresh (ADR 0026). One per build.
  """
  use Oban.Worker,
    queue: :events,
    max_attempts: 5,
    unique: [period: :infinity, keys: [:build_id]]

  alias Bree.{Builds, Jobs}
  alias Bree.Builds.Build

  def for(%Build{} = build), do: new(%{org_id: build.org_id, build_id: build.id})

  @impl true
  def perform(%Oban.Job{args: %{"org_id" => org_id, "build_id" => id}} = job) do
    Jobs.in_org(job, fn ->
      case Builds.get(org_id, id) do
        %Build{} = build -> Builds.follow_branch(build)
        nil -> :ok
      end
    end)
  end
end
