defmodule Bree.Slack.API do
  @moduledoc """
  Slack's Web API. Every call is form-encoded, with maps and lists sent as JSON
  strings, and every answer's `ok` is checked: a rate limit comes back as an
  HTTP 429 or as `ratelimited` in a 200, and both are `{:rate_limited, seconds}`.
  A missing scope is `"missing_scope: <scope>"`, naming the scope Slack wants.
  """
  require Logger

  @type error :: {:rate_limited, pos_integer} | String.t()

  @spec call(String.t() | nil, String.t(), map | keyword, keyword) ::
          {:ok, map} | {:error, error}
  def call(token, method, params, opts \\ []) do
    form =
      for {k, v} <- params, v != nil do
        {to_string(k), if(is_map(v) or is_list(v), do: Jason.encode!(v), else: to_string(v))}
      end

    auth =
      cond do
        opts[:basic] -> [auth: {:basic, elem(opts[:basic], 0) <> ":" <> elem(opts[:basic], 1)}]
        token -> [auth: {:bearer, token}]
        true -> []
      end

    case Req.post(req(), [url: method, form: form] ++ auth) do
      {:ok, %{status: 429} = resp} ->
        {:error, {:rate_limited, retry_after(resp)}}

      {:ok, %{status: 200, body: %{"ok" => true} = body}} ->
        warn(method, body)
        {:ok, body}

      {:ok, %{status: 200, body: %{"error" => e} = body}}
      when e in ["ratelimited", "too_many_requests"] ->
        {:error, {:rate_limited, body["retry_after"] || 1}}

      {:ok, %{status: 200, body: %{"error" => "missing_scope", "needed" => needed}}}
      when is_binary(needed) ->
        {:error, "missing_scope: " <> needed}

      {:ok, %{status: 200, body: %{"error" => e}}} ->
        {:error, e}

      {:ok, %{status: status}} ->
        {:error, "Slack answered #{method} with HTTP #{status}"}

      {:error, e} ->
        {:error, "Slack is unreachable: #{Exception.message(e)}"}
    end
  end

  @doc "Answers an interaction through its `response_url`."
  def respond(url, body) do
    case Req.post(req(), url: url, json: body) do
      {:ok, %{status: 200}} -> :ok
      {:ok, %{status: status}} -> {:error, "Slack answered the response URL with HTTP #{status}"}
      {:error, e} -> {:error, "Slack is unreachable: #{Exception.message(e)}"}
    end
  end

  @doc "Like `call/4`, waiting out rate limits for up to `wait` seconds in all."
  def call_waiting(token, method, params, wait \\ 30) do
    case call(token, method, params) do
      {:error, {:rate_limited, s}} when s <= wait ->
        Logger.warning("slack rate-limited #{method}; waiting #{s}s")
        Process.sleep(s * 1_000)
        call_waiting(token, method, params, wait - s)

      result ->
        result
    end
  end

  defp warn(method, %{"warning" => w}), do: Logger.warning("slack #{method}: #{w}")
  defp warn(_method, _body), do: :ok

  defp retry_after(resp) do
    case Req.Response.get_header(resp, "retry-after") do
      [s | _] -> max(String.to_integer(s), 1)
      [] -> 1
    end
  rescue
    ArgumentError -> 1
  end

  defp req do
    config = Application.get_env(:bree, __MODULE__, [])

    Req.new(
      [
        base_url: config[:url] || "https://slack.com/api/",
        retry: false,
        receive_timeout: 15_000
      ] ++ (config[:req_options] || [])
    )
  end
end
