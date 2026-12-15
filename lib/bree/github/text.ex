defmodule Bree.GitHub.Text do
  @moduledoc """
  What Bree posts on GitHub (ADR 0036): the agent's Markdown, with team
  mentions (`@org/team`) and mentions of Bree itself neutralized so a reply
  can't ping a team or mention Bree, cut to GitHub's limit of 65,536
  characters with an open code block closed.
  """

  @limit 65_536
  @zwj "\u200D"
  @note "\n\n_(cut short: the rest is in the conversation in Bree)_"

  def limit, do: @limit

  @doc "The agent's Markdown, made safe to post as the app `slug`."
  def outbound(markdown, slug), do: markdown |> neutralize(slug) |> cut(@limit)

  @doc "Team mentions and mentions of the app `slug`, made into plain text."
  def neutralize(markdown, slug) do
    markdown
    |> String.replace(
      ~r/(?<![\w@\/.-])@([A-Za-z0-9][A-Za-z0-9-]*\/[A-Za-z0-9][\w.-]*)/u,
      "@" <> @zwj <> "\\1"
    )
    |> neutralize_self(slug)
  end

  defp neutralize_self(text, slug) when is_binary(slug) and slug != "" do
    Regex.replace(
      Regex.compile!("(?<![\\w@/.-])@(" <> Regex.escape(slug) <> ")(?![\\w-])", "iu"),
      text,
      "@" <> @zwj <> "\\1"
    )
  end

  defp neutralize_self(text, _slug), do: text

  @doc "The text cut to `limit` characters, with an open code block closed and a note."
  def cut(text, limit) do
    if String.length(text) <= limit do
      text
    else
      cut = String.slice(text, 0, max(limit - String.length(@note) - 4, 0))
      fence = if rem(length(String.split(cut, "```")) - 1, 2) == 1, do: "\n```", else: ""
      cut <> fence <> @note
    end
  end
end
