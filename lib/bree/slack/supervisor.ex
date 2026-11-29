defmodule Bree.Slack.Supervisor do
  @moduledoc "Slack's processes: one server per active thread, and the sweeper."
  use Supervisor

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    sweeper =
      if Application.get_env(:bree, Bree.Slack.Sweeper, [])[:enabled] == false,
        do: [],
        else: [Bree.Slack.Sweeper]

    children =
      [
        {Registry, keys: :unique, name: Bree.Slack.Registry},
        {DynamicSupervisor, name: Bree.Slack.ThreadSupervisor, strategy: :one_for_one},
        {Task.Supervisor, name: Bree.Slack.TaskSupervisor}
      ] ++ sweeper

    Supervisor.init(children, strategy: :one_for_one)
  end
end
