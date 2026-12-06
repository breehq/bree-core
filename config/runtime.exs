import Config

# Releases serve HTTP only with PHX_SERVER set.
if System.get_env("PHX_SERVER") do
  config :bree, BreeWeb.Endpoint, server: true
end

config :bree, BreeWeb.Endpoint, http: [port: String.to_integer(System.get_env("PORT", "4100"))]

# The DNS name that resolves to every core node's address (ADR 0028). Without
# it this node is on its own; rel/env.sh.eex sets up distribution to match.
if query = System.get_env("BREE_CLUSTER_QUERY"), do: config(:bree, :cluster_query, query)

# Peers named outright, for nodes run side by side in development: node@host, comma-separated.
if config_env() != :prod do
  if nodes = System.get_env("BREE_CLUSTER_NODES") do
    config :bree,
           :cluster_nodes,
           nodes |> String.split(",", trim: true) |> Enum.map(&String.to_atom(String.trim(&1)))
  end
end

# Where people's browsers reach this server; otherwise each request's own URL is used.
if url = System.get_env("BREE_PUBLIC_URL"), do: config(:bree, :public_url, url)

if config_env() == :prod do
  config :bree, Bree.Runtimes,
    spec_file:
      System.get_env("BREE_SANDBOX_SPEC_FILE") ||
        raise(
          "BREE_SANDBOX_SPEC_FILE is required: the actor template organizations' agents start from"
        )

  if url = System.get_env("BREE_BUILDER_URL"), do: config(:bree, Bree.Builder, url: url)

  config :bree, Bree.Secrets.Keyring,
    impl: Bree.Secrets.Keyring.Local,
    key_file:
      System.get_env("BREE_INSTALL_KEY_FILE") ||
        raise("BREE_INSTALL_KEY_FILE is required: the key that wraps organizations' data keys")
end

# The webhook listener (ADR 0017): its own port, the only one meant to face the internet.
if port = System.get_env("BREE_WEBHOOK_PORT"),
  do: config(:bree, BreeWeb.Webhooks, server: true, port: String.to_integer(port))

# The public URL providers deliver webhooks to, ending before /webhooks/<provider>.
if url = System.get_env("BREE_WEBHOOK_URL"), do: config(:bree, :webhook_url, url)

# How long an agent at work has, once its sandbox's worker is going away, before it's suspended.
if seconds = System.get_env("BREE_EVICTION_WAIT_SECONDS"),
  do: config(:bree, Bree.Agents.Server, eviction_wait_ms: String.to_integer(seconds) * 1000)

# Sign in with GitHub (ADR 0011): the install's GitHub App or OAuth app.
if client_id = System.get_env("BREE_GITHUB_CLIENT_ID") do
  config :bree, Bree.Auth.Providers.GitHub,
    client_id: client_id,
    client_secret_file:
      System.get_env("BREE_GITHUB_CLIENT_SECRET_FILE") ||
        raise("BREE_GITHUB_CLIENT_SECRET_FILE is required with BREE_GITHUB_CLIENT_ID"),
    web_url: System.get_env("BREE_GITHUB_WEB_URL"),
    api_url: System.get_env("BREE_GITHUB_API_URL")
end

# The core's client for Substrate's control API. In dev and test the defaults are the
# identity `bin/dev core` writes to the home repo's .dev/, with the core cloned at <home>/core.
substrate_env = fn var, dev_default ->
  System.get_env(var) ||
    if config_env() == :prod,
      do: raise("environment variable #{var} is missing"),
      else: dev_default
end

substrate_identity = Path.expand("../.dev/core-identity", File.cwd!())

config :bree, Bree.Substrate.GRPC,
  endpoint: substrate_env.("BREE_SUBSTRATE_ENDPOINT", "localhost:18443"),
  server_name: System.get_env("BREE_SUBSTRATE_SERVER_NAME", "api.ate-system.svc"),
  ca_file: substrate_env.("BREE_SUBSTRATE_CA_FILE", Path.join(substrate_identity, "ca.pem")),
  token_file:
    substrate_env.("BREE_SUBSTRATE_TOKEN_FILE", Path.join(substrate_identity, "ateapi.token"))

if config_env() == :prod do
  database_url =
    System.get_env("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  config :bree, Bree.Repo.Postgres,
    url: database_url,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    socket_options: maybe_ipv6

  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"

  config :bree, Bree.ActorAuth,
    issuer: System.get_env("BREE_ACTOR_JWT_ISSUER", "https://idp.ate-system.svc"),
    audience: System.get_env("BREE_ACTOR_JWT_AUDIENCE", "bree-core"),
    jwks_connect_url: System.get_env("BREE_ACTOR_JWT_CONNECT_URL"),
    ca_file: System.get_env("BREE_ACTOR_JWT_CA_FILE"),
    server_name: System.get_env("BREE_ACTOR_JWT_SERVER_NAME")

  config :bree, BreeWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base
end
