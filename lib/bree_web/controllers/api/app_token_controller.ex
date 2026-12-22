defmodule BreeWeb.Api.AppTokenController do
  @moduledoc """
  An app's token exchange (ADR 0039, RFC 8693): its signed assertion for an
  access token. The assertion authenticates the request. Errors follow OAuth's
  shape, as sign-in's do.
  """
  use BreeWeb, :controller

  require Logger
  alias Bree.Apps.Tokens

  @exchange_grant "urn:ietf:params:oauth:grant-type:token-exchange"
  @jwt "urn:ietf:params:oauth:token-type:jwt"

  def token(conn, %{
        "grant_type" => @exchange_grant,
        "subject_token" => assertion,
        "subject_token_type" => @jwt
      })
      when is_binary(assertion) do
    case Application.get_env(:bree, :public_url) do
      url when is_binary(url) and url != "" ->
        exchange(conn, assertion, String.trim_trailing(url, "/"))

      _ ->
        oauth_error(conn, :invalid_request, "this server has no public URL: set BREE_PUBLIC_URL")
    end
  end

  def token(conn, %{"grant_type" => @exchange_grant}),
    do:
      oauth_error(
        conn,
        :invalid_request,
        "subject_token is required, with subject_token_type #{@jwt}"
      )

  def token(conn, _params),
    do: oauth_error(conn, :unsupported_grant_type, "use the token-exchange grant")

  defp exchange(conn, assertion, audience) do
    case Tokens.exchange(assertion, audience) do
      {:ok, response} ->
        conn |> no_store() |> json(response)

      {:error, reason} ->
        Logger.info("app assertion refused: #{inspect(reason)}")
        oauth_error(conn, :invalid_grant, describe(reason))
    end
  end

  defp describe(:not_on), do: "the app isn't on in that organization"
  defp describe(:disabled), do: "the app is disabled"
  defp describe(:replayed), do: "the assertion was already used"
  defp describe(:not_unattended), do: "no tools are listed for the app to work by itself"
  defp describe(:credential_expired), do: "the delegated credential has expired"
  defp describe(:expired), do: "the assertion has expired"
  defp describe(:issued_in_the_future), do: "the assertion was issued in the future"
  defp describe(:lives_too_long), do: "an assertion lasts at most 300 seconds"
  defp describe(:bad_audience), do: "aud isn't this server's public URL"
  defp describe(:unsupported_alg), do: "sign with ES256, RS256, PS256 or EdDSA"
  defp describe(:unknown_kid), do: "no key of the app has that kid"
  defp describe({:claim, claim}), do: "the #{claim} claim is missing or isn't valid"
  defp describe(_), do: "the assertion isn't valid"

  defp oauth_error(conn, code, description) do
    conn
    |> put_status(400)
    |> no_store()
    |> json(%{error: code, error_description: description, message: description})
  end

  defp no_store(conn), do: put_resp_header(conn, "cache-control", "no-store")
end
