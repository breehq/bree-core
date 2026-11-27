defmodule Bree.Builder do
  @moduledoc """
  The core's client for bree-builder (ADR 0016): validating definitions,
  storing source trees by content per organization, and building images.
  The builder authenticates the core by its service-account token.
  """

  @type error ::
          {:error,
           %{status: integer() | nil, error: String.t(), message: String.t(), body: map()}}

  @callback validate(%{String.t() => String.t()}) :: {:ok, map()} | error
  @callback missing(Ecto.UUID.t(), [String.t()]) :: {:ok, [String.t()]} | error
  @callback put_blob(Ecto.UUID.t(), String.t(), iodata()) :: :ok | error
  @callback put_tree(Ecto.UUID.t(), [map()]) :: {:ok, String.t()} | error
  @doc "Fetches a git ref into the organization's source store: its tree, commit and full ref name."
  @callback fetch_git(Ecto.UUID.t(), String.t(), String.t() | nil, map() | nil) ::
              {:ok, %{tree: String.t(), commit: String.t(), ref: String.t()}} | error
  @doc "Runs a build, calling `fun` with each event, and returns the last."
  @callback build(Ecto.UUID.t(), map(), (map() -> any())) :: {:ok, map()} | error

  def validate(envs), do: impl().validate(envs)
  def missing(org_id, hashes), do: impl().missing(org_id, hashes)
  def put_blob(org_id, hash, body), do: impl().put_blob(org_id, hash, body)
  def put_tree(org_id, entries), do: impl().put_tree(org_id, entries)
  def fetch_git(org_id, url, ref, credential), do: impl().fetch_git(org_id, url, ref, credential)
  def build(org_id, request, fun), do: impl().build(org_id, request, fun)

  defp impl, do: Application.get_env(:bree, __MODULE__, [])[:impl] || Bree.Builder.HTTP
end
