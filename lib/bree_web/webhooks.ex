defmodule BreeWeb.Webhooks do
  @moduledoc """
  The webhook listener (ADR 0017): its own server and port, serving only
  `POST /webhooks/<provider>`, so exposing it to the internet exposes nothing
  else. Every delivery's signature is checked before its body is read as data.
  """
  use Plug.Router
  require Logger
  alias Bree.{GitProvider, GitWebhooks}
  alias Bree.Slack.{Events, Interactions}

  @max_body 25 * 1024 * 1024
  @max_slack_body 1024 * 1024

  plug :available
  plug :match
  plug :dispatch

  def call(conn, opts) do
    super(conn, opts)
  rescue
    error -> BreeWeb.Unavailable.answer(conn, error, __STACKTRACE__)
  end

  defp available(conn, _opts) do
    if Bree.Owning.verified?(), do: conn, else: conn |> closing() |> send_resp(503, "") |> halt()
  end

  # Slack wants an answer within 3 seconds: messages are recorded, then handled.
  post "/webhooks/slack/events" do
    slack(conn, fn body ->
      case Events.receive(body) do
        :ok -> send_resp(conn, 200, "")
        {:challenge, c} -> conn |> put_resp_content_type("text/plain") |> send_resp(200, c)
        {:error, :malformed} -> send_resp(conn, 400, "")
      end
    end)
  end

  post "/webhooks/slack/interactions" do
    slack(conn, fn body ->
      case Interactions.receive(body) do
        :ok -> send_resp(conn, 200, "")
        {:error, :malformed} -> send_resp(conn, 400, "")
      end
    end)
  end

  # Extensions' inbound connectors (ADR 0030).
  post "/hooks/:org/:extension/:name" do
    case read(conn, 5_000_000) do
      {:ok, body, conn} ->
        case Bree.Extensions.Connectors.receive(org, extension, name, conn.req_headers, body) do
          :ok -> send_resp(conn, 202, "")
          :duplicate -> send_resp(conn, 200, "")
          {:error, :not_found} -> conn |> closing() |> send_resp(404, "")
          {:error, :too_large} -> refuse(conn, 413, :too_large)
          {:error, :rate_limited} -> refuse(conn, 429, :rate_limited)
          {:error, :malformed} -> send_resp(conn, 400, "")
          {:error, reason} -> refuse(conn, 401, reason)
        end

      {:error, :too_large, conn} ->
        refuse(conn, 413, :too_large)

      {:error, :malformed} ->
        conn |> closing() |> send_resp(400, "")
    end
  end

  post "/webhooks/:provider" do
    with {:ok, provider} <- known(provider),
         {:ok, body, conn} <- read(conn, @max_body) do
      case provider.verify_webhook(conn.req_headers, body) do
        {:ok, delivery} ->
          case GitWebhooks.receive(provider, delivery, body) do
            :accepted -> send_resp(conn, 202, "")
            :ignored -> send_resp(conn, 202, "")
            :duplicate -> send_resp(conn, 200, "")
            {:error, :malformed} -> send_resp(conn, 400, "")
          end

        {:error, :not_configured} ->
          refuse(conn, 503, :not_configured)

        {:error, reason} ->
          refuse(conn, 401, reason)
      end
    else
      :not_found -> conn |> closing() |> send_resp(404, "")
      {:error, :too_large, conn} -> refuse(conn, 413, :too_large)
      {:error, :malformed} -> conn |> closing() |> send_resp(400, "")
    end
  end

  match _ do
    conn |> closing() |> send_resp(404, "")
  end

  defp slack(conn, handle) do
    conn = Plug.Conn.put_private(conn, :provider, "slack")

    case read(conn, @max_slack_body) do
      {:ok, body, conn} ->
        case Events.verify(conn.req_headers, body) do
          :ok -> handle.(body)
          {:error, :not_configured} -> refuse(conn, 503, :not_configured)
          {:error, :malformed} -> send_resp(conn, 400, "")
          {:error, reason} -> refuse(conn, 401, reason)
        end

      {:error, :too_large, conn} ->
        refuse(conn, 413, :too_large)

      {:error, :malformed} ->
        conn |> closing() |> send_resp(400, "")
    end
  end

  defp known(id) do
    case GitProvider.get(id) do
      nil -> :not_found
      provider -> {:ok, provider}
    end
  end

  defp read(conn, max) do
    case Plug.Conn.read_body(conn, length: max, read_length: 1_000_000) do
      {:ok, body, conn} -> {:ok, body, conn}
      {:more, _, conn} -> {:error, :too_large, conn}
      {:error, _} -> {:error, :malformed}
    end
  end

  defp refuse(conn, status, reason) do
    Logger.warning("webhook refused: #{reason}",
      provider: conn.path_params["provider"] || conn.private[:provider]
    )

    conn |> closing() |> send_resp(status, "")
  end

  # A refused request's body may be partly unread; the connection mustn't carry it into the next one.
  defp closing(conn), do: put_resp_header(conn, "connection", "close")
end
