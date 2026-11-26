defmodule BreeWeb.Api.AuthController do
  @moduledoc """
  CLI sign-in (ADR 0011): the device authorization and token endpoints of
  RFC 8628 and RFC 6749, and token revocation (RFC 7009). Errors follow OAuth's
  shape, `error` and `error_description`, plus `message` like the rest of the API.
  """
  use BreeWeb, :controller

  alias Bree.Auth.{DeviceFlow, Sessions}
  alias BreeWeb.URLs

  def device(conn, params) do
    case DeviceFlow.start(params) do
      {:ok, auth, %{device_code: device_code, expires_in: expires_in, interval: interval}} ->
        uri = URLs.base(conn) <> "/device"

        json(conn, %{
          device_code: device_code,
          user_code: auth.user_code,
          verification_uri: uri,
          verification_uri_complete: uri <> "?" <> URI.encode_query(%{code: auth.user_code}),
          expires_in: expires_in,
          interval: interval
        })

      {:error, code, description} ->
        oauth_error(conn, code, description)
    end
  end

  @device_grant "urn:ietf:params:oauth:grant-type:device_code"

  def token(conn, %{"grant_type" => @device_grant} = params) do
    case DeviceFlow.exchange(params["device_code"], wait(params["wait"])) do
      {:ok, tokens} -> conn |> no_store() |> json(tokens)
      {:error, code} -> oauth_error(conn, code, describe(code))
    end
  end

  def token(conn, %{"grant_type" => "refresh_token", "refresh_token" => refresh}) do
    case Sessions.refresh(refresh) do
      {:ok, tokens} -> conn |> no_store() |> json(tokens)
      {:error, code} -> oauth_error(conn, code, describe(code))
    end
  end

  def token(conn, _params),
    do: oauth_error(conn, :unsupported_grant_type, "use the device_code or refresh_token grant")

  def revoke(conn, %{"token" => token}) when is_binary(token) do
    :ok = Sessions.revoke_token(token)
    json(conn, %{})
  end

  def revoke(conn, _params), do: oauth_error(conn, :invalid_request, "token is required")

  defp wait(n) when is_integer(n) and n > 0, do: n

  defp wait(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} when n > 0 -> n
      _ -> 0
    end
  end

  defp wait(_), do: 0

  defp describe(:authorization_pending), do: "waiting for the person to approve the sign-in"
  defp describe(:access_denied), do: "the sign-in was denied"
  defp describe(:expired_token), do: "the sign-in expired; start again with: bree auth login"

  defp describe(:invalid_grant),
    do: "that code or token isn't valid; sign in again with: bree auth login"

  defp oauth_error(conn, code, description) do
    conn
    |> put_status(400)
    |> no_store()
    |> json(%{error: code, error_description: description, message: description})
  end

  defp no_store(conn), do: put_resp_header(conn, "cache-control", "no-store")
end
