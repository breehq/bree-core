defmodule BreeWeb.Internal.CredentialController do
  @moduledoc """
  The one endpoint that returns a secret's value (ADR 0012). Only bree-egress
  may call it, proving who it is with its projected service-account token.
  """
  use BreeWeb, :controller
  require Logger
  alias BreeWeb.Api.Errors

  plug :authenticate

  def fetch(conn, %{"uri" => uri, "actor_spiffe_id" => sandbox}) do
    case Bree.Credentials.resolve(uri, sandbox) do
      {:ok, value} ->
        conn
        |> put_resp_header("cache-control", "no-store")
        |> json(%{secret: Base.encode64(value)})

      {:error, :invalid} ->
        Errors.send_error(conn, 400, "invalid", "unrecognized credential URI or sandbox")

      {:error, :forbidden} ->
        Errors.send_error(conn, 403, "forbidden", "this sandbox may not have that credential")

      {:error, :not_found} ->
        Errors.send_error(conn, 404, "not_found", "no such credential")
    end
  end

  def fetch(conn, _params),
    do: Errors.send_error(conn, 400, "invalid", "uri and actor_spiffe_id are required")

  defp authenticate(conn, _opts) do
    expected = Application.get_env(:bree, Bree.Kube, [])[:egress_service_account]

    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, user} <- Bree.Kube.TokenReview.review(token, "bree-core"),
         true <- (expected != nil and user == expected) || {:error, "#{user} isn't bree-egress"} do
      conn
    else
      {:error, reason} ->
        Logger.warning("credential request refused: #{reason}")
        refuse(conn)

      _ ->
        refuse(conn)
    end
  end

  defp refuse(conn),
    do: Errors.send_error(conn, 401, "unauthenticated", "only bree-egress may call this")
end
