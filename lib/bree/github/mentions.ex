defmodule Bree.GitHub.Mentions do
  @moduledoc """
  What on GitHub mentions Bree (ADR 0036). A mention is `@<app slug>` as a
  word, in any case, outside quoted lines, code blocks and inline code. It
  can be in a new comment, a review comment, a submitted review's body, or a
  new issue's or pull request's body. An edit counts only when it adds a
  mention, and nothing an app wrote is one.
  """

  @doc "Whether `text` mentions the app `slug`."
  def mentions?(text, slug) when is_binary(text) and is_binary(slug) and slug != "" do
    Regex.match?(regex(slug), plain(text))
  end

  def mentions?(_text, _slug), do: false

  defp regex(slug),
    do: Regex.compile!("(?<![\\w@/.-])@" <> Regex.escape(slug) <> "(?![\\w-])", "iu")

  @doc "The text without quoted lines, fenced code blocks and inline code spans."
  def plain(text) do
    text
    |> String.split(~r/\r?\n/)
    |> Enum.reduce({[], nil}, fn line, {acc, fence} ->
      trimmed = String.trim_leading(line)

      case {fence, Regex.run(~r/^(`{3,}|~{3,})/, trimmed)} do
        {nil, [_, open]} ->
          {acc, open}

        {nil, nil} ->
          if String.starts_with?(trimmed, ">"), do: {acc, nil}, else: {[line | acc], nil}

        {open, [_, close]} ->
          if String.first(close) == String.first(open) and
               String.length(close) >= String.length(open),
             do: {acc, nil},
             else: {acc, open}

        {open, nil} ->
          {acc, open}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
    |> Enum.join("\n")
    |> String.replace(~r/(`+)(?:(?!\1).)+?\1/su, " ")
  end

  @doc """
  The mention a delivery carries, if it's one: `{:ok, attrs}` with the
  repository's provider id, the issue or pull request, the source and its
  author, or `:ignore`.
  """
  def from_delivery(event, payload, slug) do
    with {:ok, m} <- source(event, payload),
         false <- bot?(payload, m.user),
         true <- mentions?(m.body, slug),
         false <- mentions?(m.previous, slug),
         %{"id" => author_id, "login" => login} when is_integer(author_id) <- m.user,
         %{"id" => repo_id} when is_integer(repo_id) <- payload["repository"],
         n when is_integer(n) <- m.number,
         {:ok, at} <- time(m.at) do
      {:ok,
       %{
         repository: to_string(repo_id),
         number: n,
         kind: m.kind,
         source_kind: m.source_kind,
         source_id: to_string(m.id),
         source_created_at: at,
         review_thread_id: m[:review_thread_id] && to_string(m.review_thread_id),
         author_id: to_string(author_id),
         author_login: login,
         payload: Map.reject(m.payload, fn {_, v} -> is_nil(v) end)
       }}
    else
      _ -> :ignore
    end
  end

  defp source("issue_comment", %{"action" => action, "comment" => c, "issue" => issue} = p)
       when action in ["created", "edited"] do
    with {:ok, previous} <- previous(p) do
      {:ok,
       %{
         kind: if(issue["pull_request"], do: "pull_request", else: "issue"),
         number: issue["number"],
         source_kind: "issue_comment",
         id: c["id"],
         body: c["body"],
         previous: previous,
         user: c["user"],
         at: c["created_at"],
         payload: %{"body" => c["body"], "url" => c["html_url"]}
       }}
    end
  end

  defp source(
         "pull_request_review_comment",
         %{"action" => action, "comment" => c, "pull_request" => pr} = p
       )
       when action in ["created", "edited"] do
    with {:ok, previous} <- previous(p) do
      {:ok,
       %{
         kind: "pull_request",
         number: pr["number"],
         source_kind: "review_comment",
         id: c["id"],
         review_thread_id: c["in_reply_to_id"] || c["id"],
         body: c["body"],
         previous: previous,
         user: c["user"],
         at: c["created_at"],
         payload: %{
           "body" => c["body"],
           "url" => c["html_url"],
           "path" => c["path"],
           "line" => c["line"] || c["original_line"],
           "diff_hunk" => c["diff_hunk"]
         }
       }}
    end
  end

  defp source(
         "pull_request_review",
         %{"action" => action, "review" => r, "pull_request" => pr} = p
       )
       when action in ["submitted", "edited"] do
    with {:ok, previous} <- previous(p) do
      {:ok,
       %{
         kind: "pull_request",
         number: pr["number"],
         source_kind: "review",
         id: r["id"],
         body: r["body"],
         previous: previous,
         user: r["user"],
         at: r["submitted_at"],
         payload: %{"body" => r["body"], "url" => r["html_url"], "state" => r["state"]}
       }}
    end
  end

  defp source("issues", %{"action" => action, "issue" => i} = p)
       when action in ["opened", "edited"] do
    with {:ok, previous} <- previous(p) do
      {:ok, opened("issue", i, previous)}
    end
  end

  defp source("pull_request", %{"action" => action, "pull_request" => pr} = p)
       when action in ["opened", "edited"] do
    with {:ok, previous} <- previous(p) do
      {:ok, opened("pull_request", pr, previous)}
    end
  end

  defp source(_event, _payload), do: :ignore

  defp opened(kind, item, previous) do
    %{
      kind: kind,
      number: item["number"],
      source_kind: kind,
      id: item["id"],
      body: item["body"],
      previous: previous,
      user: item["user"],
      at: item["created_at"],
      payload: %{"body" => item["body"], "url" => item["html_url"], "title" => item["title"]}
    }
  end

  # The text before an edit; an edit that didn't change the text isn't a new mention.
  defp previous(%{"action" => "edited", "changes" => %{"body" => %{"from" => from}}}),
    do: {:ok, from || ""}

  defp previous(%{"action" => "edited"}), do: :ignore
  defp previous(_payload), do: {:ok, nil}

  @doc "Whether the delivery's sender or the text's author is an app."
  def bot?(payload, user),
    do: get_in(payload, ["sender", "type"]) == "Bot" or match?(%{"type" => "Bot"}, user)

  defp time(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      # GitHub's times have whole seconds; the column keeps microseconds.
      {:ok, %DateTime{microsecond: {us, _}} = dt, _} -> {:ok, %{dt | microsecond: {us, 6}}}
      _ -> :error
    end
  end

  defp time(_), do: :error
end
