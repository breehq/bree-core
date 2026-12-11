defmodule Bree.Golden.Builder do
  @moduledoc """
  The builder for golden tests: every repository fetches at one commit, and
  defines the environments the test says (none by default), on either node.
  """
  @behaviour Bree.Builder

  @commit String.duplicate("c", 40)

  def commit, do: @commit

  @doc "Every fetch defines `environment` with `digest` and `contents`, until `clear/0`."
  def define(environment, digest, contents),
    do: :persistent_term.put({__MODULE__, :head}, %{environment => {digest, contents}})

  def clear, do: :persistent_term.erase({__MODULE__, :head})

  @doc false
  def head, do: :persistent_term.get({__MODULE__, :head}, %{})

  defp defined do
    case Application.get_env(:bree, :test_node) do
      node when is_atom(node) and node not in [nil] and node != node() ->
        :erpc.call(node, __MODULE__, :head, [])

      _ ->
        head()
    end
  end

  @impl true
  def fetch_git(_org, _url, ref, _cred) do
    head = defined()

    {:ok,
     %{
       tree: String.duplicate("a", 64),
       commit: @commit,
       ref: "refs/heads/" <> (ref || "main"),
       environments: Map.keys(head),
       digests: Map.new(head, fn {name, {digest, _}} -> {name, digest} end),
       contents: Map.new(head, fn {name, {_, contents}} -> {name, contents} end)
     }}
  end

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
