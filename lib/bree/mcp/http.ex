defmodule Bree.MCP.HTTP do
  @moduledoc """
  HTTP to MCP servers and their authorization servers, bounded: HTTPS only,
  no redirects, the host resolved once and the request pinned to a public
  address, bodies capped and every request ended at its deadline.

  Config (`:bree, Bree.MCP`): `allow_http` and `allow_private` (false; for
  development and tests), `max_response_bytes` (1 MiB).
  """

  alias Bree.Extensions.Fetch

  @doc """
  Sends a request: `method`, `url`, `headers`, and `body` (`{:json, term}`,
  `{:form, keyword}` or nil). Returns `{:ok, %{status, headers, body}}` with
  the raw body, or `{:error, message}`.
  """
  def request(method, url, headers, body, timeout_ms) do
    with {:ok, uri} <- check_url(url),
         {:ok, target, connect} <- target(uri) do
      opts =
        [
          method: method,
          url: URI.to_string(target),
          headers: headers ++ [{"host", host_header(uri)}],
          connect_options: connect ++ [timeout: min(timeout_ms, 10_000)]
        ] ++ body(body)

      case Fetch.request(opts, max_bytes(), timeout_ms) do
        {:ok, %{status: s, headers: h, body: b}} -> {:ok, %{status: s, headers: h, body: b}}
        {:error, :too_large} -> {:error, "its answer was larger than #{max_bytes()} bytes"}
        {:error, :timeout} -> {:error, "no answer within #{div(timeout_ms, 1000)}s"}
        {:error, e} -> {:error, "it couldn't be reached: #{Fetch.describe(e)}"}
      end
    end
  end

  defp body(nil), do: []
  defp body({:json, term}), do: [json: term]
  defp body({:form, kv}), do: [form: kv]

  defp host_header(%URI{host: h, port: p, scheme: s}) do
    if (s == "https" and p == 443) or (s == "http" and p == 80), do: h, else: "#{h}:#{p}"
  end

  @doc "Checks that `url` is one the core may call: `{:ok, uri}` or `{:error, message}`."
  def check_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: h} = uri when is_binary(h) and h != "" ->
        {:ok, uri}

      %URI{scheme: "http", host: h} = uri when is_binary(h) and h != "" ->
        if config(:allow_http),
          do: {:ok, uri},
          else: {:error, "#{url} isn't HTTPS; MCP servers are reached over HTTPS"}

      _ ->
        {:error, "#{inspect(url)} isn't an https URL"}
    end
  end

  def check_url(_), do: {:error, "the URL is a string"}

  defp target(%URI{host: host} = uri) do
    case Bree.PublicAddress.resolve(host, config(:allow_private) == true) do
      {:ok, ip} ->
        connect = if ip == host or "[" <> host <> "]" == ip, do: [], else: [hostname: host]
        {:ok, %{uri | host: String.trim(ip, "[") |> String.trim("]")}, connect}

      {:error, :unresolved} ->
        {:error, "#{host} doesn't resolve"}

      {:error, :private} ->
        {:error, "#{host} resolves to a private address, which the core doesn't call"}
    end
  end

  defp max_bytes, do: config(:max_response_bytes) || 1_048_576

  @doc false
  def config(key), do: Application.get_env(:bree, Bree.MCP, [])[key]
end
