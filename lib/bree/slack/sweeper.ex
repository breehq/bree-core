defmodule Bree.Slack.Sweeper do
  @moduledoc """
  Hands back to their threads what was recorded and never finished, such as
  across a restart: Slack messages not yet handled, and replies not yet posted.
  Run every minute (`Bree.Jobs.Sweep`).
  """
  require Logger
  alias Bree.Repo
  alias Bree.Slack.{Threads, ThreadServer}

  @older_than_s 30

  def sweep(older_than_s \\ @older_than_s) do
    for {connection, row} <- Threads.stalled(older_than_s) do
      Logger.info("handing a stalled slack message back to its thread",
        org_id: connection.org_id,
        slack_message: row.id
      )

      Repo.with_org(connection.org_id, fn -> ThreadServer.inbound(connection, row) end)
    end

    for {thread, run_id} <- Threads.unposted(older_than_s) do
      Logger.info("handing an unposted reply back to its thread",
        org_id: thread.org_id,
        run_id: run_id
      )

      ThreadServer.notify(thread, {:run_ended, run_id})
    end

    :ok
  end
end
