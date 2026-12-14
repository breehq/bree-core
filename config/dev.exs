import Config

config :bree, Bree.Repo.Postgres,
  username: "bree",
  password: "bree",
  hostname: "localhost",
  port: String.to_integer(System.get_env("BREE_PG_PORT", "54329")),
  database: System.get_env("BREE_DB", "bree_dev"),
  stacktrace: true,
  show_sensitive_data_on_connection_error: true,
  pool_size: 10

config :bree, BreeWeb.Endpoint,
  # Sandboxes in the dev cluster reach the tool gateway on the VM's address.
  http: [ip: {0, 0, 0, 0}],
  check_origin: false,
  code_reloader: true,
  debug_errors: true,
  # Signs browser sessions, so each machine generates its own; it's never committed.
  secret_key_base:
    (fn ->
       path = Path.expand("../.dev-secret-key-base", __DIR__)

       case File.read(path) do
         {:ok, key} ->
           String.trim(key)

         {:error, _} ->
           key = :crypto.strong_rand_bytes(48) |> Base.encode64()
           File.write!(path, key)
           File.chmod!(path, 0o600)
           key
       end
     end).()

config :bree, dev_routes: true

config :bree, Bree.Auth.Providers.Dev, enabled: true

# Wraps organizations' data keys (ADR 0012); generated per machine, never committed.
config :bree, Bree.Secrets.Keyring,
  impl: Bree.Secrets.Keyring.Local,
  key_file:
    (fn ->
       path = Path.expand("../.dev-install-key", __DIR__)

       unless File.exists?(path) do
         File.write!(path, Base.encode64(:crypto.strong_rand_bytes(32)))
         File.chmod!(path, 0o600)
       end

       path
     end).()

config :logger, :default_formatter, format: "[$level] $message\n"

# JSON lines beside the console, which bin/dev core ships to VictoriaLogs (ADR 0015).
config :bree, :logger, [
  {:handler, :json_file, :logger_std_h,
   %{
     level: :info,
     config: %{file: ~c"#{Path.expand("../../.dev/run/core.jsonl", __DIR__)}"},
     formatter: {Bree.LogFormatter, %{}}
   }}
]

config :phoenix, :stacktrace_depth, 20

config :phoenix, :plug_init_mode, :runtime

# The dev cluster, as connected by `bin/dev core` in the home repo.
dev_state = Path.expand("../../.dev", __DIR__)

config :bree, Bree.Runner,
  impl: Bree.Runner.HTTP,
  # dev/router-bridge in the home repo: OTP can't present Substrate's Ed25519-signed client certificate.
  router_url: "http://127.0.0.1:18446",
  router_server_name: "atenet-router.ate-system.svc",
  ca_file: Path.join(dev_state, "core-identity/ca.pem"),
  client_cert_file: Path.join(dev_state, "core-identity/router.pem"),
  signing_key_file: Path.join(dev_state, "core-keys/core.key.pem")

# The sandbox spec bin/dev-deploy in the substrate repo writes (ADR 0012).
config :bree, Bree.Runtimes, spec_file: Path.expand("../../substrate/.dev-sandbox.json", __DIR__)

config :bree, Bree.Agents.Provisioner,
  tool_gateway_url: "http://core.bree-dev.svc.cluster.local:80/mcp",
  git_gateway_url: "http://bree-gitgw.bree-system.svc.cluster.local:80",
  tool_gateway_audience: "bree-core"

# bree-egress proves itself with a projected service-account token, checked by
# TokenReview against the dev cluster (written by bin/dev core).
config :bree, Bree.Kube,
  api_url:
    (fn ->
       path = Path.join(dev_state, "core-identity/kube-api-url")
       if File.exists?(path), do: path |> File.read!() |> String.trim()
     end).(),
  ca_file: Path.join(dev_state, "core-identity/kube-ca.pem"),
  token_file: Path.join(dev_state, "core-identity/kube.token"),
  egress_service_account: "system:serviceaccount:bree-system:bree-egress",
  gitgw_service_account: "system:serviceaccount:bree-system:bree-gitgw"

# bree-builder, port-forwarded by bin/dev core.
config :bree, Bree.Builder, url: "http://127.0.0.1:18447"

config :bree, Bree.SandboxAuth,
  jwks_connect_url: "https://localhost:18445",
  ca_file: Path.join(dev_state, "core-identity/ca.pem"),
  server_name: "idp.ate-system.svc"

# Workers registered by URL (ADR 0030): development only.
config :bree, Bree.Extensions,
  url_workers: true,
  api_url: System.get_env("BREE_EXTENSIONS_API_URL", "http://127.0.0.1:4100/ext/v1")

# MCP servers on this machine, such as the test server (dev/test_mcp.exs): development only.
config :bree, Bree.MCP, allow_http: true, allow_private: true
