defmodule Bree.Claims.Janitor do
  @moduledoc """
  Gives up the claims of processes that have stopped, however they stopped,
  so another instance needn't wait for this one's lease to take them.
  """
  use GenServer
  require Logger
  alias Bree.Claims

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc false
  def watch(pid, claim), do: GenServer.cast(__MODULE__, {:watch, pid, claim})

  @doc false
  def unwatch(pid, claim), do: GenServer.cast(__MODULE__, {:unwatch, pid, claim})

  @impl true
  def init(_opts), do: {:ok, %{}}

  @impl true
  def handle_cast({:watch, pid, claim}, watched),
    do: {:noreply, Map.put(watched, Process.monitor(pid), {pid, claim})}

  def handle_cast({:unwatch, pid, claim}, watched) do
    {gone, kept} = Enum.split_with(watched, fn {_ref, held} -> held == {pid, claim} end)
    for {ref, _} <- gone, do: Process.demonitor(ref, [:flush])
    {:noreply, Map.new(kept)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, watched) do
    {{_pid, claim}, watched} = Map.pop(watched, ref)

    try do
      Claims.release(claim)
    catch
      kind, reason -> Logger.warning("releasing a claim failed: #{inspect({kind, reason})}")
    end

    {:noreply, watched}
  end
end
