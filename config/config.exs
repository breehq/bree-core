import Config

config :bree,
  ecto_repos: [Bree.Repo.Postgres],
  generators: [timestamp_type: :utc_datetime, binary_id: true]

config :bree, Bree.Repo.Postgres, priv: "priv/repo"

config :bree, BreeWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [json: BreeWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Bree.PubSub

config :bree, Bree.Substrate, impl: Bree.Substrate.GRPC

config :bree, Bree.ActorAuth,
  issuer: "https://idp.ate-system.svc",
  audience: "bree-core"

config :bree, Bree.Tools,
  tools: [
    Bree.Tools.Whoami,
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
    Bree.Tools.Environments.RunInEnvironment,
    Bree.Tools.Environments.EnvironmentInfo,
    Bree.Tools.Environments.MoveToEnvironment
  ]

config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

config :phoenix, :json_library, Jason

import_config "#{config_env()}.exs"
