defmodule Bree.Slack.Supervisor do
  @moduledoc "Slack's processes: one server per active thread."
  use Supervisor

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    children = [
      {Registry, keys: :unique, name: Bree.Slack.Registry},
      {DynamicSupervisor, name: Bree.Slack.ThreadSupervisor, strategy: :one_for_one}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
