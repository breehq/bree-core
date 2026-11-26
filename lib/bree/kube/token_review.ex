defmodule Bree.Kube.TokenReview do
  @moduledoc """
  Checks a Kubernetes service-account token with the API server's TokenReview,
  for callers that authenticate with a projected token (bree-egress, ADR 0012).
  Config (`:bree, Bree.Kube`): `api_url`, `ca_file`, and `token_file` for the
  core's own credential, which needs `tokenreviews/create`.
  """

  @callback review(token :: String.t(), audience :: String.t()) ::
              {:ok, username :: String.t()} | {:error, String.t()}

  def review(token, audience), do: impl().review(token, audience)

  defp impl, do: Application.get_env(:bree, __MODULE__, [])[:impl] || Bree.Kube.TokenReview.HTTP
end
