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

# JSON lines on stdout, collected in the cluster (ADR 0015).
config :logger, :default_handler, formatter: {Bree.LogFormatter, %{}}
