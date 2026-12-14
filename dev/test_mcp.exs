# Runs Bree.TestMCPServer for development:
#   nix develop -c mix run --no-start dev/test_mcp.exs [--port 4310] [--ip 0.0.0.0] [--auth none|bearer:TOKEN|oauth]
Code.require_file("../test/support/test_mcp_server.ex", __DIR__)

{opts, _, invalid} =
  OptionParser.parse(System.argv(), strict: [port: :integer, ip: :string, auth: :string])

invalid == [] || raise "unknown options: #{inspect(invalid)}"

auth =
  case Keyword.get(opts, :auth, "none") do
    "none" -> :none
    "oauth" -> :oauth
    "bearer:" <> token when token != "" -> {:bearer, token}
    other -> raise "--auth must be none, bearer:TOKEN or oauth, got #{inspect(other)}"
  end

{:ok, ip} = opts |> Keyword.get(:ip, "127.0.0.1") |> String.to_charlist() |> :inet.parse_address()
{:ok, _} = Application.ensure_all_started(:bandit)

{:ok, server} =
  Bree.TestMCPServer.start_link(ip: ip, port: Keyword.get(opts, :port, 4310), auth: auth)

base = Bree.TestMCPServer.url(server)
IO.puts("Test MCP server (auth: #{inspect(auth)})")
IO.puts("  MCP endpoint:         #{base}/mcp")

if auth == :oauth do
  IO.puts("  Resource metadata:    #{base}/.well-known/oauth-protected-resource")
  IO.puts("  Authorization server: #{base}/.well-known/oauth-authorization-server")
end

Process.sleep(:infinity)
