defmodule Bree.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    Logger.add_handlers(:bree)
    Bree.Jobs.attach()

    # What the node owns through its instance stops with it (ADR 0028), under
    # Bree.Owning. Everything else serves requests whether or not it's running.
    owning = [
      Bree.Instance,
      Bree.Claims.Janitor,
      Bree.Auth.SetupCodes,
      Bree.Agents.Supervisor,
      {Task.Supervisor, name: Bree.Builds.Supervisor},
      {Task.Supervisor, name: Bree.Background},
      {Registry, keys: :unique, name: Bree.Builds.Runs},
      {Registry, keys: :unique, name: Bree.Builds.Warming},
      Bree.Slack.Supervisor
    ]

    # Bree.Drain is last, so it's stopped first, while the rest still runs.
    children =
      [
        BreeWeb.Telemetry,
        Bree.Repo.Postgres,
        {DNSCluster, query: Application.get_env(:bree, :cluster_query) || :ignore},
        {Bree.ClusterPeers, Application.get_env(:bree, :cluster_nodes, [])},
        {Phoenix.PubSub, name: Bree.PubSub},
        Bree.Substrate,
        {Registry, keys: :unique, name: Bree.Activity.Registry},
        {Registry, keys: :unique, name: Bree.GitHub.Locks},
        {DynamicSupervisor, name: Bree.Activity.Watchers, strategy: :one_for_one},
        Bree.SandboxAuth,
        Bree.Extensions.TokenCache,
        Bree.MCP.Sessions,
        Bree.Slack.Channels,
        {Task.Supervisor, name: Bree.Extensions.FetchSupervisor},
        {Oban, Application.fetch_env!(:bree, Oban)},
        {Bree.Owning, owning},
        BreeWeb.Endpoint
      ] ++ webhook_listener() ++ [Bree.Drain]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Bree.Supervisor]
    Supervisor.start_link(children, opts)
  end

  defp webhook_listener do
    config = Application.get_env(:bree, BreeWeb.Webhooks, [])

    if config[:server],
      do: [
        {Bandit,
         plug: BreeWeb.Webhooks,
         scheme: :http,
         ip: config[:ip] || {0, 0, 0, 0},
         port: Keyword.fetch!(config, :port)}
      ],
      else: []
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    BreeWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
