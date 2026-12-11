defmodule Bree.Golden.Builder do
  @moduledoc "The builder for golden tests: every repository fetches at one commit and defines no environments."
  @behaviour Bree.Builder

  @impl true
  def fetch_git(_org, _url, ref, _cred),
    do:
      {:ok,
       %{
         tree: String.duplicate("a", 64),
         commit: String.duplicate("c", 40),
         ref: "refs/heads/" <> (ref || "main"),
         environments: [],
         digests: %{}
       }}

  @impl true
  def validate(_), do: {:ok, %{}}
  @impl true
  def put_archive(_, _), do: {:ok, %{}}
  @impl true
  def build(_, _, _), do: {:ok, %{"event" => "failed", "message" => "no builds in golden tests"}}
  @impl true
  def tool_caches(_), do: {:ok, []}
  @impl true
  def cancel_build(_, _), do: :ok
  @impl true
  def evict_tool_cache(_, _), do: :ok
end
