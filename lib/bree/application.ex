defmodule Bree.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    Logger.add_handlers(:bree)
    Bree.Jobs.attach()

    # Everything after Bree.Instance runs only while this node's instance is
    # live, and stops with it (ADR 0028). Bree.Drain is last, so it's stopped
    # first, while the rest still runs.
    owning =
      [
        Bree.Instance,
        Bree.Claims.Janitor,
        {Oban, Application.fetch_env!(:bree, Oban)},
        Bree.Auth.SetupCodes,
        Bree.Agents.Supervisor,
        {Task.Supervisor, name: Bree.Builds.Supervisor},
        {Registry, keys: :unique, name: Bree.Builds.Runs},
        {Registry, keys: :unique, name: Bree.Builds.Warming},
        Bree.Slack.Supervisor,
        BreeWeb.Endpoint
      ] ++ webhook_listener() ++ [Bree.Drain]

    children = [
      BreeWeb.Telemetry,
      Bree.Repo.Postgres,
      Bree.Repo.Guard,
      {DNSCluster, query: Application.get_env(:bree, :cluster_query) || :ignore},
      {Bree.ClusterPeers, Application.get_env(:bree, :cluster_nodes, [])},
      {Phoenix.PubSub, name: Bree.PubSub},
      Bree.Substrate,
      Bree.ActorAuth,
      %{
        id: :owning,
        type: :supervisor,
        start: {Supervisor, :start_link, [owning, [strategy: :rest_for_one]]}
      }
    ]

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
