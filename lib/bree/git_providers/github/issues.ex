defmodule Bree.GitProviders.GitHub.Issues do
  @moduledoc """
  Issues and pull requests on GitHub as conversations (ADR 0036): reading
  them and their comments, reacting and commenting. Bree calls as its app,
  with an installation token narrowed to one repository and to the issue and
  pull request permissions (`client/2`).
  """
  alias Bree.GitProviders.GitHub.App

  @permissions %{"issues" => "write", "pull_requests" => "write", "metadata" => "read"}
  @per_page 100
  @max_pages 10
  @login ~r/^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})$/

  @type client :: %{token: String.t(), base: String.t()}
  @type target ::
          {:issue, pos_integer} | {:issue_comment, String.t()} | {:review_comment, String.t()}

  @doc "A client for one repository of a connection."
  @spec client(Bree.Git.Connection.t(), Bree.Git.Repository.t()) ::
          {:ok, client} | {:error, term}
  def client(%{external_id: installation}, %{external_id: repo_id}) do
    with {:ok, %{token: token}} <-
           App.installation_token(String.to_integer(installation), @permissions,
             repository_ids: [String.to_integer(repo_id)]
           ) do
      {:ok, %{token: token, base: "/repositories/#{repo_id}"}}
    end
  end

  @doc "Whether the GitHub user can write to the repository, as GitHub says now."
  @spec writer?(client, String.t()) :: {:ok, boolean} | {:error, String.t()}
  def writer?(c, login) do
    if login =~ @login do
      case get(c, "/collaborators/#{login}/permission") do
        {:ok, %{"permission" => p} = body} ->
          {:ok, p in ["admin", "write"] or body["role_name"] in ["admin", "maintain", "write"]}

        {:ok, _} ->
          {:ok, false}

        {:error, :not_found} ->
          {:ok, false}

        {:error, message} ->
          {:error, message}
      end
    else
      {:ok, false}
    end
  end

  def issue(c, number), do: get(c, "/issues/#{number}")
  def pull_request(c, number), do: get(c, "/pulls/#{number}")

  @doc "Comments on an issue or pull request, updated since `since` (all when nil): `{:ok, items, more?}`."
  def comments(c, number, since), do: paged(c, "/issues/#{number}/comments", since)

  def reviews(c, number), do: paged(c, "/pulls/#{number}/reviews", nil)
  def review_comments(c, number, since), do: paged(c, "/pulls/#{number}/comments", since)

  @doc "Reacts to an issue, comment or review comment; returns the reaction's id."
  @spec react(client, target, String.t()) :: {:ok, String.t()} | {:error, term}
  def react(c, target, content) do
    with {:ok, %{"id" => id}, _} <-
           App.api(:post, c.token, c.base <> target_path(target) <> "/reactions", %{
             content: content
           }) do
      {:ok, to_string(id)}
    else
      {:ok, _, _} -> {:error, "GitHub's answer has no reaction id"}
      error -> error
    end
  end

  def unreact(c, target, reaction_id) do
    case App.api(:delete, c.token, c.base <> target_path(target) <> "/reactions/#{reaction_id}") do
      {:ok, _, _} -> :ok
      {:error, :not_found} -> :ok
      error -> error
    end
  end

  @doc "A new comment on an issue or pull request: `{:ok, id, url}`."
  def comment(c, number, body), do: created(c, "/issues/#{number}/comments", body)

  @doc "A reply in the review thread of `review_comment_id`, the thread's first comment."
  def reply(c, number, review_comment_id, body),
    do: created(c, "/pulls/#{number}/comments/#{review_comment_id}/replies", body)

  @doc "Edits a comment: `{:issue_comment, id}` or `{:review_comment, id}`."
  def edit(c, target, body) when elem(target, 0) in [:issue_comment, :review_comment] do
    case App.api(:patch, c.token, c.base <> target_path(target), %{body: body}) do
      {:ok, _, _} -> :ok
      error -> error
    end
  end

  defp created(c, path, body) do
    case App.api(:post, c.token, c.base <> path, %{body: body}) do
      {:ok, %{"id" => id} = comment, _} -> {:ok, to_string(id), comment["html_url"]}
      {:ok, _, _} -> {:error, "GitHub's answer has no comment id"}
      error -> error
    end
  end

  defp target_path({:issue, number}), do: "/issues/#{number}"
  defp target_path({:issue_comment, id}), do: "/issues/comments/#{id}"
  defp target_path({:review_comment, id}), do: "/pulls/comments/#{id}"

  defp get(c, path) do
    case App.api(:get, c.token, c.base <> path) do
      {:ok, body, _} -> {:ok, body}
      error -> error
    end
  end

  defp paged(c, path, since) do
    query = %{per_page: @per_page}
    query = if since, do: Map.put(query, :since, DateTime.to_iso8601(since)), else: query
    page(c, path, query, 1, [])
  end

  defp page(c, path, query, n, acc) do
    case get(c, path <> "?" <> URI.encode_query(Map.put(query, :page, n))) do
      {:ok, items} when is_list(items) and length(items) == @per_page and n < @max_pages ->
        page(c, path, query, n + 1, acc ++ items)

      {:ok, items} when is_list(items) and length(items) == @per_page ->
        {:ok, acc ++ items, true}

      {:ok, items} when is_list(items) ->
        {:ok, acc ++ items, false}

      {:ok, _} ->
        {:ok, acc, false}

      {:error, :not_found} ->
        {:ok, acc, false}

      {:error, message} ->
        {:error, message}
    end
  end
end
