defmodule BreeWeb.Api.GitAppController do
  @moduledoc "The install's GitHub App (ADR 0017): what an instance admin changes after creating it."
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.GitProviders.GitHub.App
  alias Bree.People
  alias BreeWeb.Api.Errors

  plug :require_scope, "setup"

  def webhook(conn, params) do
    user = conn.assigns.auth.user
    url = params["url"] || default_url()

    cond do
      not People.instance_admin?(user) ->
        Errors.send_error(
          conn,
          403,
          "forbidden",
          "only an admin of this install can change its GitHub App"
        )

      not is_binary(url) ->
        Errors.send_error(conn, 400, "invalid", "pass url, or set BREE_WEBHOOK_URL on the server")

      true ->
        case App.set_webhook(user.id, url) do
          {:ok, result} ->
            json(conn, %{webhook: result})

          {:error, :no_app} ->
            Errors.send_error(conn, 409, "not_configured", "this install has no GitHub App yet")

          {:error, :private_url} ->
            Errors.send_error(
              conn,
              400,
              "invalid",
              "#{url} isn't public; GitHub can't deliver to it"
            )

          {:error, message} when is_binary(message) ->
            Errors.send_error(conn, 502, "upstream", message)
        end
    end
  end

  defp default_url do
    case Application.get_env(:bree, :webhook_url) do
      nil -> nil
      base -> String.trim_trailing(base, "/") <> "/webhooks/github"
    end
  end
end
