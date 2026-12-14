defmodule Bree.MCP.Client do
  @moduledoc """
  The core as an MCP client over streamable HTTP (ADR 0018). It speaks
  protocol 2026-07-28 first: stateless, each request carrying its version and
  capabilities in `_meta` and the standard headers. A server that refuses
  that without a modern error is an older one, so the client falls back to
  2025-11-25 or 2025-06-18: `initialize`, then requests in the session it
  minted, which is kept per server and credential and started again when the
  server forgets it. The version a server spoke is remembered.

  Answers may be JSON or an event stream; either way the response to the
  request is what counts.
  """

  require Logger
  alias Bree.MCP.{HTTP, Server, Sessions}

  @modern "2026-07-28"
  @legacy ["2025-11-25", "2025-06-18"]
  @modern_errors [-32020, -32021, -32022, -32601, -32602]

  def versions, do: [@modern | @legacy]

  @type answer :: %{result: map, version: String.t()}

  @doc """
  Sends `method` with `params` to the server as the holder of `headers` (its
  credential), `key` naming that credential for legacy sessions. Options:
  `timeout_ms`, `name` (for `Mcp-Name`), `param_headers`.

  Returns `{:ok, %{result, version}}`, `{:error, {:unauthorized, www_authenticate}}`,
  `{:error, {:rpc, code, message}}` or `{:error, message}`.
  """
  def request(%Server{} = server, headers, key, method, params, opts \\ []) do
    case Sessions.version(server) do
      v when v in @legacy -> legacy(server, headers, key, method, params, opts, true)
      _ -> modern(server, headers, key, method, params, opts)
    end
  end

  defp modern(server, headers, key, method, params, opts) do
    id = System.unique_integer([:positive])

    meta = %{
      "io.modelcontextprotocol/protocolVersion" => @modern,
      "io.modelcontextprotocol/clientCapabilities" => %{},
      "io.modelcontextprotocol/clientInfo" => client_info()
    }

    body = %{
      jsonrpc: "2.0",
      id: id,
      method: method,
      params: Map.update(params, "_meta", meta, &Map.merge(meta, &1))
    }

    hs =
      headers ++
        [
          {"mcp-protocol-version", @modern},
          {"mcp-method", method}
        ] ++
        if(opts[:name], do: [{"mcp-name", header_value(opts[:name])}], else: []) ++
        for({h, v} <- opts[:param_headers] || [], do: {"mcp-param-" <> h, header_value(v)})

    case post(server, hs, body, opts) do
      {:ok, %{status: 200} = resp} ->
        with {:ok, result} <- response(resp, id) do
          Sessions.put_version(server, @modern)
          {:ok, %{result: result, version: @modern}}
        end

      {:ok, %{status: 401} = resp} ->
        {:error, {:unauthorized, www_authenticate(resp)}}

      {:ok, %{status: status} = resp} when status in [400, 404, 405] ->
        case modern_error(resp) do
          {:rpc, -32022, _message, data} ->
            if is_map(data) and is_list(data["supported"]) and
                 Enum.any?(data["supported"], &(&1 in @legacy)),
               do: legacy(server, headers, key, method, params, opts, true),
               else: {:error, "it supports none of the protocol versions Bree speaks"}

          {:rpc, code, message, _} ->
            {:error, {:rpc, code, message}}

          nil ->
            legacy(server, headers, key, method, params, opts, true)
        end

      {:ok, %{status: status}} ->
        {:error, "it answered with HTTP #{status}"}

      {:error, _} = e ->
        e
    end
  end

  defp legacy(server, headers, key, method, params, opts, retry?) do
    with {:ok, session} <- session(server, headers, key, opts) do
      id = System.unique_integer([:positive])
      body = %{jsonrpc: "2.0", id: id, method: method, params: params}

      hs =
        headers ++
          [{"mcp-protocol-version", session.version}] ++
          if(session.id, do: [{"mcp-session-id", session.id}], else: [])

      case post(server, hs, body, opts) do
        {:ok, %{status: 200} = resp} ->
          with {:ok, result} <- response(resp, id),
               do: {:ok, %{result: result, version: session.version}}

        {:ok, %{status: 404}} when retry? and session.id != nil ->
          Sessions.drop(server, key)
          legacy(server, headers, key, method, params, opts, false)

        {:ok, %{status: 401} = resp} ->
          Sessions.drop(server, key)
          {:error, {:unauthorized, www_authenticate(resp)}}

        {:ok, %{status: status} = resp} ->
          case modern_error(resp) do
            {:rpc, code, message, _} -> {:error, {:rpc, code, message}}
            nil -> {:error, "it answered with HTTP #{status}"}
          end

        {:error, _} = e ->
          e
      end
    end
  end

  defp session(server, headers, key, opts) do
    case Sessions.get(server, key) do
      %{} = s -> {:ok, s}
      nil -> initialize(server, headers, key, opts)
    end
  end

  defp initialize(server, headers, key, opts) do
    id = System.unique_integer([:positive])

    body = %{
      jsonrpc: "2.0",
      id: id,
      method: "initialize",
      params: %{
        protocolVersion: hd(@legacy),
        capabilities: %{},
        clientInfo: client_info()
      }
    }

    case post(server, headers, body, opts) do
      {:ok, %{status: 200} = resp} ->
        with {:ok, result} <- response(resp, id) do
          version = result["protocolVersion"]

          if version in @legacy do
            session_id = header(resp, "mcp-session-id")

            notified =
              headers ++
                [{"mcp-protocol-version", version}] ++
                if(session_id, do: [{"mcp-session-id", session_id}], else: [])

            _ =
              post(server, notified, %{jsonrpc: "2.0", method: "notifications/initialized"}, opts)

            session = %{id: session_id, version: version}
            Sessions.put(server, key, session)
            Sessions.put_version(server, version)
            {:ok, session}
          else
            {:error, "it speaks protocol #{inspect(version)}, which Bree doesn't"}
          end
        end

      {:ok, %{status: 401} = resp} ->
        {:error, {:unauthorized, www_authenticate(resp)}}

      {:ok, %{status: status}} ->
        {:error, "it refused to start a session (HTTP #{status})"}

      {:error, _} = e ->
        e
    end
  end

  defp post(server, headers, body, opts) do
    HTTP.request(
      :post,
      server.url,
      headers ++
        [
          {"accept", "application/json, text/event-stream"},
          {"content-type", "application/json"}
        ],
      {:json, body},
      opts[:timeout_ms] || 30_000
    )
  end

  defp response(%{body: body} = resp, id) do
    messages =
      if String.starts_with?(header(resp, "content-type") || "", "text/event-stream"),
        do: sse(body),
        else: json(body)

    case Enum.find(messages, &(is_map(&1) and &1["id"] == id)) do
      %{"result" => result} when is_map(result) -> {:ok, result}
      %{"error" => %{"code" => c, "message" => m}} -> {:error, {:rpc, c, m}}
      _ -> {:error, "its answer wasn't a JSON-RPC response to the request"}
    end
  end

  defp json(body) do
    case Jason.decode(body) do
      {:ok, list} when is_list(list) -> list
      {:ok, m} -> [m]
      _ -> []
    end
  end

  defp sse(body) do
    body
    |> String.replace("\r\n", "\n")
    |> String.split("\n\n")
    |> Enum.flat_map(fn event ->
      data =
        event
        |> String.split("\n")
        |> Enum.flat_map(fn
          "data:" <> d -> [String.trim_leading(d, " ")]
          _ -> []
        end)
        |> Enum.join("\n")

      if data == "", do: [], else: json(data)
    end)
  end

  defp modern_error(%{body: body}) do
    case Jason.decode(body) do
      {:ok, %{"jsonrpc" => "2.0", "error" => %{"code" => c} = e}} when c in @modern_errors ->
        {:rpc, c, e["message"], e["data"]}

      _ ->
        nil
    end
  end

  defp header(%{headers: headers}, name) do
    case headers[name] do
      [v | _] -> v
      v when is_binary(v) -> v
      _ -> nil
    end
  end

  defp www_authenticate(resp), do: header(resp, "www-authenticate")

  # Values outside visible ASCII, or that look encoded, travel base64-encoded.
  @doc false
  def header_value(v) when is_integer(v), do: Integer.to_string(v)
  def header_value(v) when is_boolean(v), do: to_string(v)

  def header_value(v) when is_binary(v) do
    plain? =
      v =~ ~r/^[\x20-\x7E\t]*$/ and String.trim(v) == v and
        not (String.starts_with?(v, "=?base64?") and String.ends_with?(v, "?="))

    if plain?, do: v, else: "=?base64?" <> Base.encode64(v) <> "?="
  end

  defp client_info, do: %{name: "bree", version: to_string(Application.spec(:bree, :vsn))}
end
