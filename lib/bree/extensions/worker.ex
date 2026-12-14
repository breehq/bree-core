defmodule Bree.Extensions.Worker do
  @moduledoc """
  The core's side of the worker protocol: `describe`, `handle` and `tool`
  calls to an extension's worker, signed with the version's secret
  (protocol, *Transport*). A worker that answers with anything but 200 and a
  JSON object has failed the attempt.
  """

  alias Bree.Extensions.Version

  @describe_timeout 15_000
  @max_answer 2_000_000

  @doc "Asks a worker at `url` to describe itself."
  @spec describe(String.t(), binary) :: {:ok, map} | {:error, String.t()}
  def describe(url, secret),
    do:
      post(
        url,
        secret,
        "/describe",
        %{"protocol" => Bree.Extensions.Manifest.protocol()},
        @describe_timeout
      )

  @doc "Sends a delivery to the version's worker."
  @spec handle(Version.t(), map, pos_integer) :: {:ok, map} | {:error, String.t()}
  def handle(%Version{origin: "build"} = version, body, timeout_ms),
    do: hosted(version, "/handle", body, timeout_ms)

  def handle(%Version{} = version, body, timeout_ms),
    do: post(version.worker_url, secret!(version), "/handle", body, timeout_ms)

  @doc "Sends a tool call to the version's worker."
  @spec tool(Version.t(), map, pos_integer) :: {:ok, map} | {:error, String.t()}
  def tool(%Version{origin: "build"} = version, body, timeout_ms),
    do: hosted(version, "/tool", body, timeout_ms)

  def tool(%Version{} = version, body, timeout_ms),
    do: post(version.worker_url, secret!(version), "/tool", body, timeout_ms)

  # A worker Bree runs is reached through its sandbox's runner, which checks the core's token.
  defp hosted(version, path, body, timeout) do
    case Bree.Extensions.Hosting.call(version, path, Jason.encode!(body), timeout) do
      {:ok, %{body: raw}} when byte_size(raw) > @max_answer ->
        {:error, "the worker's answer to #{path} was larger than #{@max_answer} bytes"}

      {:ok, %{status: status, body: raw}} ->
        answer(path, status, raw)

      {:error, %{error: "upstream_timeout"}} ->
        {:error, "the worker didn't answer #{path} within #{timeout} ms"}

      {:error, %{message: m}} ->
        {:error, "the worker couldn't be reached for #{path}: #{m}"}
    end
  end

  @doc "The value of the signature header for `body` at `now` (unix seconds)."
  def signature(secret, body, now \\ System.system_time(:second)) do
    mac = :crypto.mac(:hmac, :sha256, secret, "#{now}.#{body}") |> Base.encode16(case: :lower)
    "t=#{now},v1=#{mac}"
  end

  defp secret!(%Version{org_id: org_id, id: id, worker_secret: sealed}) do
    case Bree.Secrets.unseal(org_id, "extension_worker:" <> id, sealed) do
      {:ok, secret} -> secret
      {:error, _} -> raise "the worker's secret can't be opened with this install's keyring"
    end
  end

  defp post(url, secret, path, body, timeout) do
    json = Jason.encode!(body)

    opts =
      [
        method: :post,
        url: String.trim_trailing(url, "/") <> path,
        body: json,
        headers: [
          {"content-type", "application/json"},
          {"bree-signature", signature(secret, json)}
        ],
        connect_options: [timeout: min(timeout, 5_000)]
      ] ++ req_options()

    case Bree.Extensions.Fetch.request(opts, @max_answer, timeout) do
      {:ok, %{status: status, body: raw}} ->
        answer(path, status, raw)

      {:error, :timeout} ->
        {:error, "the worker didn't answer #{path} within #{timeout} ms"}

      {:error, :too_large} ->
        {:error, "the worker's answer to #{path} was larger than #{@max_answer} bytes"}

      {:error, e} ->
        {:error,
         "the worker couldn't be reached for #{path}: #{Bree.Extensions.Fetch.describe(e)}"}
    end
  end

  defp answer(path, 200, raw) do
    case Jason.decode(raw) do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, "the worker answered #{path} with something other than a JSON object"}
    end
  end

  defp answer(path, status, raw),
    do: {:error, "the worker answered #{path} with #{status}: #{String.slice(raw || "", 0, 500)}"}

  defp req_options, do: Application.get_env(:bree, __MODULE__, [])[:req_options] || []
end
