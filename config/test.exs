import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :bree, Bree.Repo.Postgres,
  username: "bree",
  password: "bree",
  hostname: "localhost",
  port: String.to_integer(System.get_env("BREE_PG_PORT", "54329")),
  database: "bree_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :bree, BreeWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "TprS3cu+lQ528JqnMBqJ5LgNNs9A82JpGSk7DIjUBMmiY3picMjRPthw7DYzKD1P",
  server: false

config :bree, Bree.Substrate, impl: Bree.SubstrateMock
config :bree, Bree.Builder, impl: Bree.BuilderMock

config :bree, Bree.Auth.SetupCodes, announce: false

config :bree, Bree.Kube.TokenReview, impl: Bree.TokenReviewMock

config :bree, Bree.Kube,
  egress_service_account: "system:serviceaccount:bree-system:bree-egress",
  gitgw_service_account: "system:serviceaccount:bree-system:bree-gitgw"

config :bree, Bree.Secrets.Keyring,
  impl: Bree.Secrets.Keyring.Local,
  key_file: Path.expand("../test/support/install-key", __DIR__)

config :bree, Bree.Auth.Providers.GitHub,
  client_id: "test-client",
  client_secret_file: Path.expand("../test/support/github-client-secret", __DIR__),
  req_options: [plug: {Req.Test, Bree.Auth.Providers.GitHub}]

config :bree, Bree.Tools, tools: [Bree.Tools.Whoami, Bree.TestTools.FrontOnly]

# The private half is in test/support/actor_jwt.ex.
config :bree, Bree.ActorAuth,
  static_jwks: %{
    "keys" => [
      %{
        "kty" => "EC",
        "kid" => "test-key",
        "use" => "sig",
        "alg" => "ES256",
        "crv" => "P-256",
        "x" => "ok-zKLnLRRtgFXzpEwP1aBi8GspdCToHaBJLGoPoyeY",
        "y" => "CdURBhnYN43tpE6OtMeij9y8ZZyiJqkdQ5ajMNjmFzU"
      }
    ]
  }

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

config :bree, Bree.Runner, impl: Bree.RunnerMock

config :bree, Bree.Agents.Provisioner,
  tool_gateway_url: "http://core.test.svc:80/mcp",
  git_gateway_url: "http://gitgw.test.svc:80",
  tool_gateway_audience: "bree-core"

config :bree, Bree.Agents.Server, idle_ms: 50, provision_retry_ms: 20, provision_wait_ms: 0
config :bree, Bree.Agents.Sweeper, enabled: false
config :bree, Bree.Runtimes.Sweeper, enabled: false

config :bree, Bree.Runtimes,
  spec_file: Path.expand("../test/support/sandbox-spec.json", __DIR__),
  autostart: false,
  poll_ms: 10

config :bree, Bree.GitProviders.GitHub,
  req_options: [plug: {Req.Test, Bree.GitProviders.GitHub.App}]
