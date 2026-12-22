import Config

config :bree,
  ecto_repos: [Bree.Repo.Postgres],
  generators: [timestamp_type: :utc_datetime, binary_id: true]

# A connection lost is tried again within seconds of the database coming back.
config :bree, Bree.Repo.Postgres, priv: "priv/repo", backoff_max: 5_000

config :bree, BreeWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [json: BreeWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Bree.PubSub

# Jobs (ADR 0028), on the core's own database.
config :bree, Oban,
  repo: Bree.Repo.Postgres,
  engine: Oban.Engines.Basic,
  queues: [events: 10, provisioning: 5, sweeps: 1, extensions: 20, extension_routing: 5],
  # How long a stopping node lets its running jobs finish.
  shutdown_grace_period: 60_000,
  plugins: [
    {Oban.Plugins.Pruner, max_age: 7 * 86_400},
    {Oban.Plugins.Lifeline, rescue_after: :timer.minutes(30)},
    {Oban.Plugins.Cron,
     crontab:
       for(
         what <- ~w(builds runtimes slack github tasks approvals apps),
         do: {"* * * * *", Bree.Jobs.Sweep, args: %{what: what}}
       ) ++ [{"* * * * *", Bree.Jobs.ExtensionTimers, args: %{sweep: true}}]}
  ]

config :bree, Bree.Substrate, impl: Bree.Substrate.GRPC

# Extensions' schedules run in named time zones (ADR 0030). The database ships
# with each release; the core never fetches it.
config :elixir, :time_zone_database, Tzdata.TimeZoneDatabase
config :tzdata, :autoupdate, :disabled

config :bree, Bree.SandboxAuth,
  issuer: "https://idp.ate-system.svc",
  audience: "bree-core"

config :bree, Bree.Tools,
  tools: [
    Bree.Tools.Help,
    Bree.Tools.Whoami,
    Bree.Tools.Respond,
    Bree.Tools.Extensions.Guide,
    Bree.Tools.Extensions.EventTypes,
    Bree.Tools.Extensions.EventSamples,
    Bree.Tools.Extensions.ListExtensions,
    Bree.Tools.Extensions.Deliveries,
    Bree.Tools.Slack.Channels,
    Bree.Tools.Git.ListRepositories,
    Bree.Tools.Tasks.ListTasks,
    Bree.Tools.Tasks.StartTask,
    Bree.Tools.Tasks.MessageTask,
    Bree.Tools.Tasks.TaskStatus,
    Bree.Tools.Tasks.TaskEvents,
    Bree.Tools.Tasks.StopTask,
    Bree.Tools.Tasks.CancelTask,
    Bree.Tools.Git.OpenPullRequest,
    Bree.Tools.Environments.ValidateEnvironment,
    Bree.Tools.Environments.BuildEnvironment,
    Bree.Tools.Environments.EnvironmentInfo,
    Bree.Tools.Environments.MoveToEnvironment,
    Bree.Tools.Network.NetworkPolicy,
    Bree.Tools.Network.RequestNetworkAccess,
    Bree.Tools.ToolPolicy,
    Bree.Tools.RequestProfileActivation
  ]

config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

config :phoenix, :json_library, Jason
config :phoenix, :filter_parameters, ~w(password token credential)

import_config "#{config_env()}.exs"
