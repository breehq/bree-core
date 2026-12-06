import Config

# TLS ends at the install's ingress, which redirects to HTTPS: in the cluster,
# gateways and sandboxes reach the core over plain HTTP by its Service name.
config :logger, level: :info

# How long a stopping node waits for traffic to stop reaching it (ADR 0028).
config :bree, Bree.Drain, endpoints_ms: 10_000

# JSON lines on stdout, collected in the cluster (ADR 0015).
config :logger, :default_handler, formatter: {Bree.LogFormatter, %{}}
