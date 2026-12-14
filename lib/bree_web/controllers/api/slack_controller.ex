defmodule BreeWeb.Api.SlackController do
  @moduledoc "The install's Slack app and an organization's Slack workspaces (ADR 0024)."
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.Slack
  alias BreeWeb.Api.Errors
  alias BreeWeb.URLs

  plug :require_scope, "setup" when action in [:create_app, :update_app]
  plug :require_scope, "write" when action in [:disconnect]

  # The app is the install's; its workspaces are an organization's, read in its scope.
  def action(conn, opts) do
    case conn.assigns[:scope] do
      %{org: org} -> Bree.Repo.with_org(org.id, fn -> super(conn, opts) end)
      _ -> super(conn, opts)
    end
  end

  def create_app(conn, %{"configuration_token" => token} = params) when is_binary(token) do
    with url when is_binary(url) <- Application.get_env(:bree, :webhook_url) || :no_webhook_url,
         {:ok, app, events} <-
           Slack.create_app(
             conn.assigns.auth.user,
             token,
             params["name"] || "Bree",
             URLs.base(conn),
             String.trim_trailing(url, "/")
           ) do
      events =
        case events do
          :verified -> %{verified: true}
          {:unverified, e} -> %{verified: false, error: e}
        end

      conn |> put_status(201) |> json(%{app: app(app), events_url: events})
    else
      :no_webhook_url ->
        Errors.send_error(
          conn,
          409,
          "not_configured",
          "set BREE_WEBHOOK_URL to the webhook listener's public URL first"
        )

      {:error, reason} ->
        error(conn, reason)
    end
  end

  def create_app(conn, _params),
    do: Errors.send_error(conn, 400, "invalid", "configuration_token is required")

  def update_app(conn, %{"configuration_token" => token}) when is_binary(token) do
    with url when is_binary(url) <- Application.get_env(:bree, :webhook_url) || :no_webhook_url,
         {:ok, app} <-
           Slack.update_app(
             conn.assigns.auth.user,
             token,
             URLs.base(conn),
             String.trim_trailing(url, "/")
           ) do
      json(conn, %{app: app(app), scopes: Slack.bot_scopes()})
    else
      :no_webhook_url ->
        Errors.send_error(
          conn,
          409,
          "not_configured",
          "set BREE_WEBHOOK_URL to the webhook listener's public URL first"
        )

      {:error, reason} ->
        error(conn, reason)
    end
  end

  def update_app(conn, _params),
    do: Errors.send_error(conn, 400, "invalid", "configuration_token is required")

  def channels(conn, params) do
    case Slack.Channels.list(conn.assigns.scope, name: params["name"]) do
      {:ok, channels} -> json(conn, %{channels: channels})
      {:error, {:no_workspace, message}} -> Errors.send_error(conn, 409, "not_connected", message)
      {:error, message} -> Errors.send_error(conn, 502, "slack", message)
    end
  end

  def show(conn, _params) do
    scope = conn.assigns.scope
    app = Slack.app()

    json(conn, %{
      app: app && app(app),
      connections: Enum.map(Slack.connections(scope), &connection/1),
      install_url:
        app && scope.principal.role == "owner" &&
          URLs.base(conn) <> "/slack/install?" <> URI.encode_query(org: scope.org.slug)
    })
  end

  def disconnect(conn, %{"team_id" => team_id}) do
    case Slack.disconnect(conn.assigns.scope, team_id) do
      {:ok, c} -> json(conn, %{connection: connection(c)})
      {:error, reason} -> error(conn, reason)
    end
  end

  defp app(app), do: %{app_id: app.app_id, client_id: app.client_id, name: app.name}

  defp connection(c),
    do: %{
      team_id: c.team_id,
      team: c.team_name,
      bot_user_id: c.bot_user_id,
      status: c.status,
      connected_at: c.inserted_at
    }

  defp error(conn, :not_an_admin),
    do:
      Errors.send_error(
        conn,
        403,
        "forbidden",
        "only an admin of this install can create its Slack app"
      )

  defp error(conn, :no_app),
    do:
      Errors.send_error(
        conn,
        409,
        "not_configured",
        "this install has no Slack app yet: bree slack app create"
      )

  defp error(conn, :exists),
    do: Errors.send_error(conn, 409, "conflict", "this install already has a Slack app")

  defp error(conn, :not_an_owner),
    do:
      Errors.send_error(
        conn,
        403,
        "forbidden",
        "only an owner of this organization can change its Slack setup"
      )

  defp error(conn, :not_found),
    do: Errors.send_error(conn, 404, "not_found", "no Slack workspace with that id is connected")

  defp error(conn, message) when is_binary(message),
    do: Errors.send_error(conn, 502, "slack", message)
end
