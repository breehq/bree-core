defmodule Bree.Builder do
  @moduledoc """
  The core's client for bree-builder (ADR 0016): validating definitions,
  fetching git refs and workspace archives into its per-organization source store, and building images.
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
          environments: [String.t()],
          digests: %{String.t() => String.t()}
        }

  @doc "Fetches a git ref into the organization's source store: its tree, commit, full ref name and the environments it defines."
  @callback fetch_git(Ecto.UUID.t(), String.t(), String.t() | nil, map() | nil) ::
              {:ok, fetched} | error
  @doc "Stores a gzipped tar of a workspace's files as a tree: its digest, the environments it defines and their digests."
  @callback put_archive(Ecto.UUID.t(), binary) ::
              {:ok, %{tree: String.t(), environments: [String.t()], digests: map}} | error
  @doc "A stored tree's files: `%{\"path\", \"mode\", \"hash\", \"size\"}`, the hash a sha256 of the content."
  @callback source_entries(Ecto.UUID.t(), String.t()) :: {:ok, [map()]} | error
  @doc "Runs a build, calling `fun` with each event, and returns the last."
  @callback build(Ecto.UUID.t(), map(), (map() -> any())) :: {:ok, map()} | error
  @doc "The organization's tool caches: `%{\"name\", \"layers\", \"bytes\", \"created\"}` (ADR 0023)."
  @callback tool_caches(Ecto.UUID.t()) :: {:ok, [map()]} | error
  @doc "Stops a running build."
  @callback cancel_build(Ecto.UUID.t(), Ecto.UUID.t()) :: :ok | error
  @doc "Empties a tool cache, so builds start it afresh."
  @callback evict_tool_cache(Ecto.UUID.t(), String.t()) :: :ok | error

  def validate(envs), do: impl().validate(envs)
  def fetch_git(org_id, url, ref, credential), do: impl().fetch_git(org_id, url, ref, credential)
  def put_archive(org_id, archive), do: impl().put_archive(org_id, archive)
  def source_entries(org_id, tree), do: impl().source_entries(org_id, tree)
  def build(org_id, request, fun), do: impl().build(org_id, request, fun)
  def tool_caches(org_id), do: impl().tool_caches(org_id)
  def cancel_build(org_id, build_id), do: impl().cancel_build(org_id, build_id)
  def evict_tool_cache(org_id, name), do: impl().evict_tool_cache(org_id, name)

  defp impl, do: Application.get_env(:bree, __MODULE__, [])[:impl] || Bree.Builder.HTTP
end
