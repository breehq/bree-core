defmodule Bree.TestJobs do
  @moduledoc """
  Runs enqueued jobs in tests, as Oban's queues do in production: in a
  process of their own, soon after they're enqueued, scheduled ones included.
  Start it with `start_supervised!/1` in a test whose sandbox is shared.
  """
  use GenServer

  @queues [:events, :provisioning, :sweeps, :extensions, :extension_routing]
  @every_ms 20

  def start_link(_ \\ []), do: GenServer.start_link(__MODULE__, nil)

  @doc "Runs every job enqueued so far, in the calling process."
  def drain do
    for queue <- @queues, do: Oban.drain_queue(queue: queue, with_scheduled: true)
    :ok
  end

  @impl true
  def init(nil) do
    # Stopping waits for the job that's running: its database call isn't cut off.
    Process.flag(:trap_exit, true)
    Process.send_after(self(), :drain, @every_ms)
    {:ok, nil}
  end

  @impl true
  def handle_info(:drain, state) do
    drain()
    Process.send_after(self(), :drain, @every_ms)
    {:noreply, state}
  end
end
