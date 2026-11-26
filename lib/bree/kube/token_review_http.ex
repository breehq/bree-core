defmodule Bree.Kube.TokenReview.HTTP do
  @moduledoc false
  @behaviour Bree.Kube.TokenReview

  @impl true
  def review(token, audience) do
    config = Application.fetch_env!(:bree, Bree.Kube)
    credential = config[:token_file] |> File.read!() |> String.trim()

    Req.post(
      url: config[:api_url] <> "/apis/authentication.k8s.io/v1/tokenreviews",
      headers: [authorization: "Bearer " <> credential],
      json: %{
        apiVersion: "authentication.k8s.io/v1",
        kind: "TokenReview",
        spec: %{token: token, audiences: [audience]}
      },
      connect_options: [transport_opts: [cacertfile: config[:ca_file]]],
      retry: false,
      receive_timeout: 5_000
    )
    |> case do
      {:ok,
       %{
         status: 201,
         body: %{"status" => %{"authenticated" => true, "user" => %{"username" => user}} = status}
       }} ->
        if audience in (status["audiences"] || [audience]),
          do: {:ok, user},
          else: {:error, "token audience mismatch"}

      {:ok, %{status: 201, body: %{"status" => status}}} ->
        {:error, "token rejected: #{status["error"] || "not authenticated"}"}

      {:ok, %{status: s}} ->
        {:error, "TokenReview answered #{s}"}

      {:error, e} ->
        {:error, "TokenReview failed: #{Exception.message(e)}"}
    end
  end
end
