defmodule BreeWeb.MCPController do
  use BreeWeb, :controller

  alias BreeWeb.MCP

  def action(%{assigns: %{tool_context: ctx}} = conn, opts),
    do: Bree.Repo.with_org(ctx.org.id, fn -> super(conn, opts) end)

  def action(conn, opts), do: super(conn, opts)

  def post(conn, _params) do
    version = conn |> get_req_header("mcp-protocol-version") |> List.first()

    cond do
      version && version not in MCP.supported_versions() ->
        send_json(conn, 400, MCP.error(nil, -32600, "Unsupported protocol version: #{version}"))

      Map.has_key?(conn.body_params, "_json") ->
        send_json(conn, 400, MCP.error(nil, -32600, "Batches are not supported"))

      true ->
        case MCP.handle(conn.body_params, conn.assigns.tool_context) do
          {:reply, response} -> send_json(conn, 200, response)
          :accepted -> send_resp(conn, 202, "")
        end
    end
  end

  def method_not_allowed(conn, _params) do
    conn
    |> put_resp_header("allow", "POST")
    |> send_json(405, MCP.error(nil, -32000, "Method not allowed"))
  end

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
