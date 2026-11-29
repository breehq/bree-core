defmodule Bree.Slack.Events do
  @moduledoc """
  Slack's Events API deliveries (ADR 0024), after the webhook listener checked
  their signature. An event names its workspace, which resolves to the
  organization it belongs to; an unknown or disconnected workspace is refused.
  Messages are recorded, and handled after Slack has its answer.
  """
  require Logger
  alias Bree.{Repo, Slack}
  alias Bree.Slack.{Connection, Threads}

  @max_age 300

  @doc "Checks Slack's signature over the timestamp and raw body, and refuses old requests."
  @spec verify([{String.t(), String.t()}], binary) :: :ok | {:error, atom}
  def verify(headers, body) do
    headers = Map.new(headers)

    with {:ok, secret} <- secret(),
         {ts, ""} <-
           Integer.parse(headers["x-slack-request-timestamp"] || "") || {:error, :unsigned},
         true <- abs(System.os_time(:second) - ts) <= @max_age || {:error, :stale},
         "v0=" <> _ = given <- headers["x-slack-signature"] || {:error, :unsigned} do
      expected =
        "v0=" <>
          (:crypto.mac(:hmac, :sha256, secret, "v0:#{ts}:" <> body)
           |> Base.encode16(case: :lower))

      if Plug.Crypto.secure_compare(expected, given), do: :ok, else: {:error, :bad_signature}
    else
      {:error, _} = e -> e
      _ -> {:error, :unsigned}
    end
  end

  defp secret do
    case Slack.signing_secret() do
      {:ok, secret} -> {:ok, secret}
      {:error, _} -> {:error, :not_configured}
    end
  end

  @spec receive(binary) :: :ok | {:challenge, String.t()} | {:error, :malformed}
  def receive(body) do
    case Jason.decode(body) do
      {:ok, %{"type" => "url_verification", "challenge" => challenge}}
      when is_binary(challenge) ->
        {:challenge, challenge}

      {:ok, %{"type" => "event_callback", "event" => event} = payload} when is_map(event) ->
        callback(payload, event)

      {:ok, %{"type" => type}} ->
        Logger.info("slack #{type} ignored")
        :ok

      _ ->
        {:error, :malformed}
    end
  end

  defp callback(payload, event) do
    team = payload["team_id"]
    meta = [team_id: team, event_id: payload["event_id"], event: event["type"]]

    case Slack.connection_for_team(team) do
      nil ->
        Logger.warning("slack event from a workspace no organization connected; refused", meta)

      %Connection{} = connection ->
        Logger.metadata(Keyword.put(meta, :org_id, connection.org_id))
        Repo.with_org(connection.org_id, fn -> dispatch(connection, event) end)
    end

    :ok
  end

  defp dispatch(connection, %{"type" => type} = event) when type in ["message", "app_mention"],
    do: Threads.receive(connection, event)

  defp dispatch(connection, %{"type" => "app_uninstalled"}),
    do: Slack.revoked(connection, "the app was uninstalled")

  defp dispatch(connection, %{"type" => "tokens_revoked", "tokens" => %{"bot" => [_ | _]}}),
    do: Slack.revoked(connection, "its bot token was revoked")

  defp dispatch(connection, %{"type" => "user_change", "user" => %{"deleted" => true, "id" => id}}),
       do: Slack.deactivated(connection, id)

  defp dispatch(_connection, event), do: Logger.debug("slack #{event["type"]} ignored")
end
