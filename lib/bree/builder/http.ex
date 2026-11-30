defmodule Bree.Builder.HTTP do
  @moduledoc """
  `Bree.Builder` over HTTP. Config (`:bree, Bree.Builder`): `url`; the bearer
  token is the core's service-account token (`:bree, Bree.Kube, token_file`),
  read on every call since it rotates.
  """
  @behaviour Bree.Builder
  require Logger

  @impl true
  def validate(envs), do: request(:post, "/v0/validate", json: %{environments: envs})

  @impl true
  def fetch_git(org_id, url, ref, credential) do
    with {:ok, %{"tree" => tree, "commit" => commit, "ref" => ref} = body} <-
           request(:post, "/v0/orgs/#{org_id}/sources/git",
             json: %{url: url, ref: ref || "", credential: credential},
             receive_timeout: :timer.minutes(10)
           ),
         do:
           {:ok,
            %{
              tree: tree,
              commit: commit,
              ref: ref,
              environments: body["environments"] || [],
              digests: body["digests"] || %{},
              contents: body["contents"] || %{}
            }}
  end

  @impl true
  def put_archive(org_id, archive) do
    with {:ok, %{"tree" => tree} = body} <-
           request(:post, "/v0/orgs/#{org_id}/sources/archive",
             body: archive,
             headers: [{"content-type", "application/gzip"}],
             receive_timeout: :timer.minutes(10)
           ),
         do:
           {:ok,
            %{
              tree: tree,
              environments: body["environments"] || [],
              digests: body["digests"] || %{},
              contents: body["contents"] || %{}
            }}
  end

  @impl true
  # A build is a job in the builder: a dropped stream reattaches from the last
  # event seen, and a builder that restarted runs the build again.
  @resume_window_ms 10 * 60_000

  def build(org_id, body, fun) do
    ref = make_ref()
    Process.put({__MODULE__, ref}, 0)

    seen = fn event ->
      if is_integer(event["seq"]), do: Process.put({__MODULE__, ref}, event["seq"])
      fun.(event)
    end

    try do
      attach(org_id, body, seen, ref, now_ms() + @resume_window_ms)
    after
      Process.delete({__MODULE__, ref})
    end
  end

  defp attach(org_id, body, fun, ref, deadline) do
    case stream(org_id, body, fun, Process.get({__MODULE__, ref})) do
      {:ok, %{"event" => e} = last} when e in ["built", "failed"] ->
        {:ok, last}

      {:error, %{status: status}} = error when status not in [nil, 502, 503, 504] ->
        error

      other ->
        if now_ms() < deadline do
          Logger.warning("the builder's stream ended early (#{inspect(other)}); reattaching")
          Process.sleep(2_000)
          attach(org_id, body, fun, ref, deadline)
        else
          {:error,
           error(nil, "incomplete", "lost the builder's stream and couldn't reattach", %{})}
        end
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  @impl true
  def cancel_build(org_id, build_id) do
    case request(:delete, "/v0/orgs/#{org_id}/builds/#{build_id}", []) do
      {:ok, _} -> :ok
      {:error, %{status: 404}} -> :ok
      error -> error
    end
  end

  defp stream(org_id, body, fun, after_seq) do
    into = fn
      {:data, data}, {req, %{status: status} = resp} when status not in 200..299 ->
        {:cont, {req, Req.Response.update_private(resp, :error_body, data, &(&1 <> data))}}

      {:data, data}, {req, resp} ->
        buffer = Req.Response.get_private(resp, :ndjson, "") <> data
        {lines, [rest]} = buffer |> String.split("\n") |> Enum.split(-1)

        last =
          Enum.reduce(lines, Req.Response.get_private(resp, :last), fn
            "", last ->
              last

            line, _ ->
              event = Jason.decode!(line)
              fun.(event)
              event
          end)

        resp =
          resp |> Req.Response.put_private(:ndjson, rest) |> Req.Response.put_private(:last, last)

        {:cont, {req, resp}}
    end

    case request(:post, "/v0/orgs/#{org_id}/builds",
           json: body,
           params: [after: after_seq],
           into: into,
           receive_timeout: :timer.minutes(30)
         ) do
      {:ok, %Req.Response{} = resp} ->
        case Req.Response.get_private(resp, :last) do
          nil -> {:error, error(nil, "incomplete", "the build ended without a result", %{})}
          last -> {:ok, last}
        end

      error ->
        error
    end
  end

  @impl true
  def tool_caches(org_id) do
    with {:ok, %{"tool_caches" => caches}} <- request(:get, "/v0/orgs/#{org_id}/tool-caches", []) do
      {:ok, caches}
    end
  end

  @impl true
  def evict_tool_cache(org_id, name) do
    with {:ok, _} <- request(:delete, "/v0/orgs/#{org_id}/tool-caches/#{URI.encode(name)}", []),
         do: :ok
  end

  defp request(method, path, opts) do
    with {:ok, token} <- token() do
      req =
        Req.new(
          method: method,
          base_url: Application.fetch_env!(:bree, Bree.Builder)[:url],
          url: path,
          retry: false,
          receive_timeout: 120_000,
          headers: [{"authorization", "Bearer " <> token}]
        )

      case Req.request(req, opts) do
        {:ok, %Req.Response{status: status} = resp} when status in 200..299 ->
          {:ok, if(is_map(resp.body), do: resp.body, else: resp)}

        {:ok, %Req.Response{status: status, body: body} = resp} ->
          body =
            cond do
              is_map(body) -> body
              raw = Req.Response.get_private(resp, :error_body) -> decode_error(raw)
              true -> %{}
            end

          {:error,
           error(
             status,
             body["error"] || "http_#{status}",
             body["message"] || "the builder returned #{status}",
             body
           )}

        {:error, exception} ->
          {:error,
           error(
             nil,
             "unreachable",
             "the builder can't be reached: #{Exception.message(exception)}",
             %{}
           )}
      end
    end
  end

  defp decode_error(raw) do
    case Jason.decode(raw) do
      {:ok, %{} = body} -> body
      _ -> %{}
    end
  end

  defp error(status, code, message, body),
    do: %{status: status, error: code, message: message, body: body}

  defp token do
    path = Application.fetch_env!(:bree, Bree.Kube)[:token_file]

    case File.read(path) do
      {:ok, token} ->
        {:ok, String.trim(token)}

      {:error, reason} ->
        {:error,
         error(nil, "unauthenticated", "can't read #{path}: #{:file.format_error(reason)}", %{})}
    end
  end
end
