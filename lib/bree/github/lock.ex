defmodule Bree.GitHub.Lock do
  @moduledoc """
  One writer to a GitHub thread at a time (ADR 0036): a job that takes in
  its mentions or posts to it holds the thread's claim (ADR 0028) while it
  works, so one node writes, and a local registration, so one job on that
  node does. A job that finds the thread taken is snoozed to try again.
  """
  alias Bree.Claims

  @registry Bree.GitHub.Locks

  @doc "Runs `fun` holding the thread's claim, or returns `{:snooze, seconds}` when it's taken."
  def with_thread(org_id, repository_id, number, fun) do
    key = "#{repository_id}/#{number}"

    case Registry.register(@registry, key, nil) do
      {:ok, _} ->
        try do
          case Claims.acquire("github_thread", key, org_id) do
            {:ok, claim} ->
              Claims.hold(claim)

              try do
                fun.()
              after
                Claims.release(claim)
              end

            :taken ->
              {:snooze, 2}
          end
        after
          Registry.unregister(@registry, key)
        end

      {:error, {:already_registered, _}} ->
        {:snooze, 1}
    end
  end
end
