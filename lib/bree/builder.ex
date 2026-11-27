defmodule Bree.Builder do
  @moduledoc """
  The core's client for bree-builder (ADR 0016): validating definitions,
  fetching git refs into its per-organization source store, and building images.
  The builder authenticates the core by its service-account token.
  """

  @type error ::
          {:error,
           %{status: integer() | nil, error: String.t(), message: String.t(), body: map()}}

  @callback validate(%{String.t() => String.t()}) :: {:ok, map()} | error
  @type fetched :: %{
          tree: String.t(),
          commit: String.t(),
          ref: String.t(),
          environments: [String.t()]
        }

  @doc "Fetches a git ref into the organization's source store: its tree, commit, full ref name and the environments it defines."
  @callback fetch_git(Ecto.UUID.t(), String.t(), String.t() | nil, map() | nil) ::
              {:ok, fetched} | error
  @doc "Runs a build, calling `fun` with each event, and returns the last."
  @callback build(Ecto.UUID.t(), map(), (map() -> any())) :: {:ok, map()} | error

  def validate(envs), do: impl().validate(envs)
  def fetch_git(org_id, url, ref, credential), do: impl().fetch_git(org_id, url, ref, credential)
  def build(org_id, request, fun), do: impl().build(org_id, request, fun)

  defp impl, do: Application.get_env(:bree, __MODULE__, [])[:impl] || Bree.Builder.HTTP
end
