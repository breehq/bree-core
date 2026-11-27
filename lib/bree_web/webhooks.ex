defmodule BreeWeb.Webhooks do
  @moduledoc """
  The webhook listener (ADR 0017): its own server and port, serving only
  `POST /webhooks/<provider>`, so exposing it to the internet exposes nothing
  else. Every delivery's signature is checked before its body is read as data.
  """
  use Plug.Router
  require Logger
  alias Bree.{GitProvider, GitWebhooks}

  @max_body 25 * 1024 * 1024

  plug :match
  plug :dispatch

  post "/webhooks/:provider" do
    with {:ok, provider} <- known(provider),
         {:ok, body, conn} <- read(conn),
         {:ok, delivery} <- provider.verify_webhook(conn.req_headers, body) do
      case GitWebhooks.receive(provider, delivery, body) do
        :accepted -> send_resp(conn, 202, "")
        :duplicate -> send_resp(conn, 200, "")
        {:error, :malformed} -> send_resp(conn, 400, "")
      end
    else
      :not_found -> send_resp(conn, 404, "")
      {:error, :too_large, conn} -> refuse(conn, 413, :too_large)
      {:error, :not_configured} -> refuse(conn, 503, :not_configured)
      {:error, reason} -> refuse(conn, 401, reason)
    end
  end

  match _ do
    send_resp(conn, 404, "")
  end

  defp known(id) do
    case GitProvider.get(id) do
      nil -> :not_found
      provider -> {:ok, provider}
    end
  end

  defp read(conn) do
    case Plug.Conn.read_body(conn, length: @max_body, read_length: 1_000_000) do
      {:ok, body, conn} -> {:ok, body, conn}
      {:more, _, conn} -> {:error, :too_large, conn}
      {:error, _} -> {:error, :malformed}
    end
  end

  defp refuse(conn, status, reason) do
    Logger.warning("webhook refused: #{reason}", provider: conn.path_params["provider"])
    send_resp(conn, status, "")
  end
end
