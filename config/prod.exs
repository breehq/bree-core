import Config

# HTTPS only, set at compile time.
config :bree, BreeWeb.Endpoint,
  force_ssl: [
    rewrite_on: [:x_forwarded_proto],
    exclude: [
      hosts: ["localhost", "127.0.0.1"]
    ]
  ]

config :logger, level: :info

# How long a stopping node waits for traffic to stop reaching it (ADR 0028).
config :bree, Bree.Drain, endpoints_ms: 10_000

# JSON lines on stdout, collected in the cluster (ADR 0015).
config :logger, :default_handler, formatter: {Bree.LogFormatter, %{}}
