import Config

config :bree, Bree.Repo.Postgres,
  username: "bree",
  password: "bree",
  hostname: "localhost",
  port: String.to_integer(System.get_env("BREE_PG_PORT", "54329")),
  database: "bree_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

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
  req_options: [plug: {Req.Test, Bree.Auth.Providers.GitHub}]

config :bree, Bree.Tools,
  tools: [Bree.Tools.Help, Bree.Tools.Whoami, Bree.Tools.Respond, Bree.TestTools.FrontOnly]

# The private half is in test/support/sandbox_jwt.ex.
config :bree, Bree.SandboxAuth,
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

config :logger, level: :warning

config :phoenix, :plug_init_mode, :runtime

config :phoenix,
  sort_verified_routes_query_params: true

config :bree, Bree.Runner, impl: Bree.RunnerMock

config :bree, Bree.Agents.Provisioner,
  tool_gateway_url: "http://core.test.svc:80/mcp",
  git_gateway_url: "http://gitgw.test.svc:80",
  tool_gateway_audience: "bree-core"

config :bree, Bree.Agents.Server,
  idle_ms: 50,
  front_idle_ms: 50,
  provision_retry_ms: 20,
  provision_wait_ms: 0

config :bree, Bree.Agents.Sweeper, enabled: false
config :bree, recheck_ms: 50

# Jobs are enqueued and not run; tests run them (Bree.TestJobs).
config :bree, Oban, testing: :manual

config :bree, Bree.Runtimes,
  spec_file: Path.expand("../test/support/sandbox-spec.json", __DIR__),
  poll_ms: 10,
  poll_s: 0

config :bree, Bree.GitProviders.GitHub,
  req_options: [plug: {Req.Test, Bree.GitProviders.GitHub.App}],
  redeliver_after_ms: nil

config :bree, Bree.Slack.API, req_options: [plug: {Req.Test, Bree.Slack.API}]

config :bree, retry_builds_on_secrets: false

config :bree, Bree.Extensions, url_workers: true, api_url: "http://127.0.0.1:4002/ext/v1"

config :bree, Bree.Extensions.Worker, req_options: [plug: {Req.Test, Bree.Extensions.Worker}]
config :bree, Bree.Extensions.Hosting, freeze: :sync

config :bree, Bree.Extensions.Deliveries, backoff_ms: &Bree.TestExtensions.backoff/1

config :bree, Bree.MCP, allow_http: true, allow_private: true

config :bree, Bree.Approvals, poll_ms: 50
