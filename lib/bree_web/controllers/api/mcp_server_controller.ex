defmodule BreeWeb.Api.MCPServerController do
  @moduledoc """
  The organization's MCP servers (ADR 0018): registering, changing and
  removing them (owners, setup scope), their tools, and each person's own
  authorization at servers that act as each person.
  """
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.MCP.Servers
  alias BreeWeb.Api.Errors
  alias BreeWeb.URLs

  plug :require_scope, "setup" when action in [:create, :update, :delete, :refresh]
  plug :require_scope, "write" when action in [:unlink]

  def action(conn, opts),
    do: Bree.Repo.with_org(conn.assigns.scope.org.id, fn -> super(conn, opts) end)

  def index(conn, _params) do
    scope = conn.assigns.scope
    servers = Servers.list(scope.org.id)
    json(conn, %{servers: Enum.map(servers, &view(conn, &1))})
  end

  def show(conn, %{"name" => name}) do
    case Servers.fetch(conn.assigns.scope.org.id, name) do
      {:ok, s} -> json(conn, %{server: view(conn, s)})
      {:error, reason} -> error(conn, reason)
    end
  end

  @fields ~w(name description url auth secret header prefix kinds client_id client_secret scopes)

  def create(conn, params) do
    case Servers.register(conn.assigns.scope, Map.take(params, @fields), redirect_uri(conn)) do
      {:ok, s} -> conn |> put_status(201) |> json(%{server: view(conn, s)})
      {:error, reason} -> error(conn, reason)
    end
  end

  def update(conn, %{"name" => name} = params) do
    attrs = Map.take(params, @fields -- ["name"])

    case Servers.update(conn.assigns.scope, name, attrs, redirect_uri(conn)) do
      {:ok, s} -> json(conn, %{server: view(conn, s)})
      {:error, reason} -> error(conn, reason)
    end
  end

  def delete(conn, %{"name" => name}) do
    case Servers.remove(conn.assigns.scope, name) do
      {:ok, s} -> json(conn, %{server: view(conn, s), result: "removed"})
      {:error, reason} -> error(conn, reason)
    end
  end

  def refresh(conn, %{"name" => name}) do
    case Servers.refresh(conn.assigns.scope, name) do
      {:ok, s} -> json(conn, %{server: view(conn, s)})
      {:error, reason} -> error(conn, reason)
    end
  end

  def authorization(conn, %{"name" => name}) do
    with {:ok, s} <- Servers.fetch(conn.assigns.scope.org.id, name),
         :ok <- person(s) do
      json(conn, %{
        authorization:
          Servers.authorization_view(s, conn.assigns.scope.principal, URLs.base(conn))
      })
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  def unlink(conn, %{"name" => name}) do
    with {:ok, s} <- Servers.fetch(conn.assigns.scope.org.id, name),
         :ok <- person(s),
         {:ok, s} <- Servers.unlink(conn.assigns.scope, name) do
      json(conn, %{
        authorization:
          Servers.authorization_view(s, conn.assigns.scope.principal, URLs.base(conn))
      })
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  defp person(%{auth: "person"}), do: :ok

  defp person(s),
    do: {:error, {:invalid, "#{s.name} doesn't act as each person, so there's nothing to link"}}

  defp view(conn, s), do: Servers.view(s, conn.assigns.scope.principal, URLs.base(conn))

  defp redirect_uri(conn), do: URLs.base(conn) <> "/mcp-servers/oauth/callback"

  defp error(conn, :not_an_owner),
    do:
      Errors.send_error(
        conn,
        403,
        "forbidden",
        "only an owner of this organization can change its MCP servers"
      )

  defp error(conn, :not_found),
    do: Errors.send_error(conn, 404, "not_found", "no MCP server by that name")

  defp error(conn, {:unreachable, why}),
    do:
      Errors.send_error(conn, 502, "unreachable", "the server's tools couldn't be listed: #{why}")

  defp error(conn, {:invalid, message}), do: Errors.send_error(conn, 422, "invalid", message)
end
