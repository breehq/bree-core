defmodule Bree.Runtimes.Supervisor do
  @moduledoc "Runtime provisioners, and the sweeper that starts them after a restart or a new spec."
  use Supervisor

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__.Top)

  @impl true
  def init(_opts) do
    Supervisor.init(
      [
        {Registry, keys: :unique, name: Bree.Runtimes.Registry},
        {DynamicSupervisor, name: Bree.Runtimes.Supervisor, strategy: :one_for_one},
        Bree.Runtimes.Sweeper
      ],
      strategy: :one_for_one
    )
  end
end
