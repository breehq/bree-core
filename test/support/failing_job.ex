defmodule Bree.FailingJob do
  @moduledoc "A job that fails, for tests of what's logged."
  use Oban.Worker, queue: :events, max_attempts: 2

  @impl true
  def perform(%Oban.Job{} = job), do: Bree.Jobs.in_org(job, fn -> raise "no luck" end)
end
