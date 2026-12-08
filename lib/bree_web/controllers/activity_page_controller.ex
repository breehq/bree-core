defmodule BreeWeb.ActivityPageController do
  @moduledoc """
  The activity page: an organization's activity drawn live for its owners. The
  page is static; it follows `GET /api/v0/activity` with a short-lived,
  read-only session minted for the signed-in owner, kept in the browser's
  session and reused while it has a while left.
  """
  use BreeWeb, :controller

  alias Bree.Auth.Sessions
  alias Bree.Organizations
  alias BreeWeb.{Pages, SignInController}

  @assets %{"app.js" => "text/javascript", "app.css" => "text/css"}
  @reuse_s 600

  def show(conn, %{"org" => slug}) do
    with {:ok, user} <- signed_in(conn, "/activity?" <> URI.encode_query(org: slug)),
         {:ok, _scope} <- owner(user, slug) do
      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_csp()
      |> put_resp_content_type("text/html")
      |> send_file(200, path("index.html"))
    else
      {:error, %Plug.Conn{} = conn} -> conn
      {:error, reason} -> refuse(conn, reason)
    end
  end

  def show(conn, _params),
    do:
      Pages.render(
        conn,
        :message,
        "Activity",
        %{heading: "Which organization?", body: "Open /activity?org=<organization>."},
        400
      )

  def asset(conn, %{"file" => file}) do
    case @assets[file] do
      nil ->
        send_resp(conn, 404, "")

      type ->
        conn
        |> put_resp_header("cache-control", "no-cache")
        |> put_resp_content_type(type)
        |> send_file(200, path(file))
    end
  end

  def token(conn, %{"org" => slug}) do
    with {:ok, user} <- signed_in(conn, nil),
         {:ok, scope} <- owner(user, slug) do
      key = "activity_token:" <> scope.org.id
      now = System.system_time(:second)

      {token, expires, conn} =
        case get_session(conn, key) do
          %{"token" => t, "expires" => e} when e - now > @reuse_s ->
            {t, e, conn}

          _ ->
            {:ok, _session, tokens} = Sessions.create(user.id, "activity page", ~w(read))
            expires = now + tokens.expires_in
            conn = put_session(conn, key, %{"token" => tokens.access_token, "expires" => expires})
            {tokens.access_token, expires, conn}
        end

      conn
      |> put_resp_header("cache-control", "no-store")
      |> json(%{
        access_token: token,
        expires_at: expires,
        org: scope.org.slug,
        name: scope.org.name
      })
    else
      {:error, reason} -> conn |> put_status(403) |> json(%{error: to_string(reason)})
    end
  end

  defp put_csp(conn) do
    put_resp_header(
      conn,
      "content-security-policy",
      "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; " <>
        "img-src 'self' data:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'"
    )
  end

  defp path(file), do: Application.app_dir(:bree, Path.join("priv/activity", file))

  defp signed_in(conn, return_to) do
    case SignInController.current_user(conn) do
      nil when is_binary(return_to) -> {:error, SignInController.sign_in_then(conn, return_to)}
      nil -> {:error, :signed_out}
      user -> {:ok, user}
    end
  end

  defp owner(user, slug) do
    case Organizations.scope_for(user, slug) do
      {:ok, %{principal: %{role: "owner"}} = scope} -> {:ok, scope}
      {:ok, _} -> {:error, :not_an_owner}
      {:error, _} -> {:error, :not_a_member}
    end
  end

  defp refuse(conn, :not_an_owner),
    do:
      Pages.render(
        conn,
        :message,
        "Owners only",
        %{
          heading: "Owners only",
          body: "Only an owner of the organization can see its activity."
        },
        403
      )

  defp refuse(conn, _),
    do:
      Pages.render(
        conn,
        :message,
        "Not a member",
        %{heading: "Not a member", body: "You aren't a member of that organization."},
        403
      )
end
