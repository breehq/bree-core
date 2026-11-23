defmodule Bree.Agents.Supervisor do
  @moduledoc false
  use Supervisor

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    children = [
      {Registry, keys: :unique, name: Bree.Agents.Registry},
      {DynamicSupervisor, name: Bree.Agents.ServerSupervisor, strategy: :one_for_one},
      Bree.Agents.Sweeper
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
