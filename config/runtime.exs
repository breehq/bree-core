import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/bree start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :bree, BreeWeb.Endpoint, server: true
end

config :bree, BreeWeb.Endpoint, http: [port: String.to_integer(System.get_env("PORT", "4100"))]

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
    # ssl: true,
    url: database_url,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    # For machines with several cores, consider starting multiple pools of `pool_size`
    # pool_count: 4,
    socket_options: maybe_ipv6

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"

  config :bree, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :bree, Bree.ActorAuth,
    issuer: System.get_env("BREE_ACTOR_JWT_ISSUER", "https://idp.ate-system.svc"),
    audience: System.get_env("BREE_ACTOR_JWT_AUDIENCE", "bree-core"),
    jwks_connect_url: System.get_env("BREE_ACTOR_JWT_CONNECT_URL"),
    ca_file: System.get_env("BREE_ACTOR_JWT_CA_FILE"),
    server_name: System.get_env("BREE_ACTOR_JWT_SERVER_NAME")

  config :bree, BreeWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://bandit.hexdocs.pm/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :bree, BreeWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :bree, BreeWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.
end
