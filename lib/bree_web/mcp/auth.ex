defmodule BreeWeb.MCP.Auth do
  @moduledoc """
  Authenticates MCP callers by the actor JWT that Substrate's egress gateway injects, and
  assigns `:tool_context` for the agent behind the actor.
  """
  @behaviour Plug

  import Plug.Conn
  require Logger
  alias Bree.Agents.Lookup
  alias Bree.Tools.Context

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    with {:ok, token} <- bearer(conn),
         {:ok, identity} <- Bree.ActorAuth.verify(token),
         {:ok, {agent, org}} <- lookup(identity) do
      assign(conn, :tool_context, %Context{agent: agent, org: org})
    else
      {:error, reason} ->
        Logger.warning("MCP request unauthorized: #{inspect(reason)}")

        conn
        |> put_resp_header("www-authenticate", "Bearer")
        |> put_resp_content_type("application/json")
        |> send_resp(401, Jason.encode!(BreeWeb.MCP.error(nil, -32001, "unauthorized")))
        |> halt()
    end
  end

  defp bearer(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] when token != "" -> {:ok, token}
      [] -> {:error, :missing_token}
      _ -> {:error, :malformed_authorization}
    end
  end

  defp lookup(%{atespace: atespace, actor: actor}) do
    case Lookup.by_actor(atespace, actor) do
      nil -> {:error, {:unknown_actor, "#{atespace}/#{actor}"}}
      found -> {:ok, found}
    end
  end
end
