defmodule BreeWeb.MCPLinkController do
  @moduledoc """
  Linking a signed-in person's account at an MCP server that acts as each
  person (ADR 0018), started by `bree mcp link <server>`. The server's
  authorization server says who they are there, and Bree keeps the tokens
  that act as them, for their own work.
  """
  use BreeWeb, :controller

  alias Bree.{Accounts, Repo}
  alias Bree.Accounts.Principal
  alias Bree.MCP.Servers
  alias BreeWeb.{Pages, SignInController}

  def start(conn, %{"org" => slug, "name" => name}) do
    with {:ok, user} <- signed_in(conn),
         %{} = org <- Accounts.get_organization_by_slug(slug) || :not_found,
         %Principal{} = principal <-
           Repo.with_org(org.id, fn ->
             Repo.get_by(Principal, org_id: org.id, user_id: user.id)
           end) ||
             :not_found,
         {:ok, url, pending} <- Servers.start_link(org.id, principal, name) do
      conn |> put_session(:mcp_link, pending) |> redirect(external: url)
    else
      {:error, %Plug.Conn{} = conn} ->
        conn

      :not_found ->
        page(conn, "Not found", "There's no such organization or server for you.", 404)

      {:error, :not_found} ->
        page(conn, "Not found", "There's no MCP server by that name.", 404)

      {:error, {:invalid, why}} ->
        page(conn, "Nothing to link", why, 409)
    end
  end

  def callback(conn, params) do
    pending = get_session(conn, :mcp_link)
    conn = delete_session(conn, :mcp_link)

    with %{"state" => expected} <- pending || :stale,
         true <- valid_state?(expected, params["state"]) || :stale,
         {:ok, server} <- Servers.finish_link(pending, params) do
      Pages.render(conn, :message, "Linked", %{
        heading: "Linked your account at #{server.name}",
        tone: :ok,
        body: "Bree can now use #{server.name} as you, for work you ask it to do."
      })
    else
      :stale ->
        page(conn, "Stale link", "Start again with bree mcp link <server>.")

      {:error, message} when is_binary(message) ->
        page(conn, "Couldn't link", message, 502)

      {:error, other} ->
        page(conn, "Couldn't link", inspect(other), 502)
    end
  end

  defp signed_in(conn) do
    case SignInController.current_user(conn) do
      nil ->
        {:error,
         Pages.render(
           conn,
           :message,
           "Sign in",
           %{
             heading: "Sign in first",
             tone: :error,
             body: "Sign in, then run bree mcp link again.",
             link: {"Sign in", "/signin"}
           },
           401
         )}

      user ->
        {:ok, user}
    end
  end

  defp valid_state?(expected, given) when is_binary(expected) and is_binary(given),
    do: Plug.Crypto.secure_compare(expected, given)

  defp valid_state?(_, _), do: false

  defp page(conn, heading, hint, status \\ 400),
    do:
      Pages.render(
        conn,
        :message,
        heading,
        %{heading: heading, tone: :error, body: "", hint: hint},
        status
      )
end
