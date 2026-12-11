defmodule Bree.Extensions.Worker do
  @moduledoc """
  The core's side of the worker protocol: `describe`, `handle` and `tool`
  calls to an extension's worker, signed with the version's secret
  (protocol, *Transport*). A worker that answers with anything but 200 and a
  JSON object has failed the attempt.
  """

  alias Bree.Extensions.Version

  @describe_timeout 15_000

  @doc "Asks a worker at `url` to describe itself."
  @spec describe(String.t(), binary) :: {:ok, map} | {:error, String.t()}
  def describe(url, secret),
    do: post(url, secret, "/describe", %{"protocol" => 1}, @describe_timeout)

  @doc "Sends a delivery to the version's worker."
  @spec handle(Version.t(), map, pos_integer) :: {:ok, map} | {:error, String.t()}
  def handle(%Version{} = version, body, timeout_ms),
    do: post(version.worker_url, secret!(version), "/handle", body, timeout_ms)

  @doc "Sends a tool call to the version's worker."
  @spec tool(Version.t(), map, pos_integer) :: {:ok, map} | {:error, String.t()}
  def tool(%Version{} = version, body, timeout_ms),
    do: post(version.worker_url, secret!(version), "/tool", body, timeout_ms)

  @doc "The value of the signature header for `body` at `now` (unix seconds)."
  def signature(secret, body, now \\ System.system_time(:second)) do
    mac = :crypto.mac(:hmac, :sha256, secret, "#{now}.#{body}") |> Base.encode16(case: :lower)
    "t=#{now},v1=#{mac}"
  end

  defp secret!(%Version{org_id: org_id, id: id, worker_secret: sealed}) do
    {:ok, secret} = Bree.Secrets.unseal(org_id, "extension_worker:" <> id, sealed)
    secret
  end

  defp post(url, secret, path, body, timeout) do
    json = Jason.encode!(body)

    request =
      Req.new(
        [
          url: String.trim_trailing(url, "/") <> path,
          body: json,
          headers: [
            {"content-type", "application/json"},
            {"bree-signature", signature(secret, json)}
          ],
          receive_timeout: timeout,
          connect_options: [timeout: min(timeout, 5_000)],
          retry: false,
          redirect: false,
          decode_body: false
        ] ++ req_options()
      )

    case Req.post(request) do
      {:ok, %{status: 200, body: raw}} ->
        case Jason.decode(raw) do
          {:ok, %{} = map} -> {:ok, map}
          _ -> {:error, "the worker answered #{path} with something other than a JSON object"}
        end

      {:ok, %{status: status, body: raw}} ->
        {:error,
         "the worker answered #{path} with #{status}: #{String.slice(to_string(raw), 0, 500)}"}

      {:error, %{reason: :timeout}} ->
        {:error, "the worker didn't answer #{path} within #{timeout} ms"}

      {:error, e} ->
        {:error, "the worker couldn't be reached for #{path}: #{Exception.message(e)}"}
    end
  end

  defp req_options, do: Application.get_env(:bree, __MODULE__, [])[:req_options] || []
end
