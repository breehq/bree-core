defmodule Bree.Slack.Sweeper do
  @moduledoc "Hands Slack messages that were recorded but never handled, such as across a restart, back to their threads."
  use GenServer
  require Logger
  alias Bree.Repo
  alias Bree.Slack.{Threads, ThreadServer}

  @every_ms 60_000
  @older_than_s 30

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    Process.send_after(self(), :sweep, 5_000)
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    for {connection, row} <- Threads.stalled(@older_than_s) do
      Logger.info("handing a stalled slack message back to its thread",
        org_id: connection.org_id,
        slack_message: row.id
      )

      Repo.with_org(connection.org_id, fn -> ThreadServer.inbound(connection, row) end)
    end

    Process.send_after(self(), :sweep, @every_ms)
    {:noreply, state}
  end
end
