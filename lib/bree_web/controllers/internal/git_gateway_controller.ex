defmodule BreeWeb.Internal.GitGatewayController do
  @moduledoc """
  The git gateway's questions to the core (ADR 0017). Only bree-gitgw may ask,
  proving who it is with its projected service-account token. A grant carries a
  credential, so it's never cached.
  """
  use BreeWeb, :controller
  require Logger
  alias Bree.Git.Gateway
  alias BreeWeb.Api.Errors

  plug :authenticate

  def authorize(
        conn,
        %{"actor_token" => token, "repository" => repo, "service" => service} = params
      )
      when is_binary(repo) and is_binary(service) do
    case Gateway.authorize(token, repo, service, params["updates"]) do
      {:ok, grant} ->
        conn |> put_resp_header("cache-control", "no-store") |> json(grant)

      {:error, :unauthorized} ->
        Errors.send_error(conn, 401, "unauthenticated", "the sandbox's token didn't verify")

      {:error, {:forbidden, message}} ->
        Errors.send_error(conn, 403, "forbidden", message)
    end
  end

  def authorize(conn, _params),
    do:
      Errors.send_error(conn, 400, "invalid", "actor_token, repository and service are required")

  def report(conn, %{"decision_id" => id, "status" => status}) when is_integer(status) do
    case Gateway.report(id, status) do
      :ok -> send_resp(conn, 204, "")
      {:error, :not_found} -> Errors.send_error(conn, 404, "not_found", "no such push decision")
    end
  end

  def report(conn, _params),
    do: Errors.send_error(conn, 400, "invalid", "decision_id and status are required")

  defp authenticate(conn, _opts) do
    expected = Application.get_env(:bree, Bree.Kube, [])[:gitgw_service_account]

    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, user} <- Bree.Kube.TokenReview.review(token, "bree-core"),
         true <- (expected != nil and user == expected) || {:error, "#{user} isn't bree-gitgw"} do
      conn
    else
      {:error, reason} ->
        Logger.warning("git gateway request refused: #{reason}")
        refuse(conn)

      _ ->
        refuse(conn)
    end
  end

  defp refuse(conn) do
    conn
    |> Errors.send_error(401, "unauthenticated", "only bree-gitgw may call this")
    |> halt()
  end
end
