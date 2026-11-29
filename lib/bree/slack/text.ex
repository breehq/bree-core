defmodule Bree.Slack.Text do
  @moduledoc """
  Text between Slack and agents. Inbound, Slack's markup becomes plain text:
  mentions become names, links become bare URLs. Outbound, agents write
  Markdown, sent as Slack's `markdown_text`; broadcasts can't ping anyone and
  the length stays within Slack's limit.
  """

  @limit 11_500
  @zwsp "​"

  @doc "Slack's markup as plain text. `name` turns a user ID into a display name."
  def inbound(text, name) when is_binary(text) do
    text
    |> String.replace(~r/<@([UW][A-Z0-9]+)(?:\|[^>]*)?>/, fn m ->
      [_, id] = Regex.run(~r/<@([UW][A-Z0-9]+)/, m)
      "@" <> name.(id)
    end)
    |> String.replace(~r/<#C[A-Z0-9]+\|([^>]*)>/, "#\\1")
    |> String.replace(~r/<!(here|channel|everyone)(?:\|[^>]*)?>/, "@\\1")
    |> String.replace(~r/<!subteam\^[A-Z0-9]+\|([^>]*)>/, "\\1")
    |> String.replace(~r/<((?:https?|mailto):[^|>]+)\|([^>]+)>/, "\\2 (\\1)")
    |> String.replace(~r/<((?:https?|mailto):[^>]+)>/, "\\1")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&amp;", "&")
  end

  def inbound(nil, _name), do: ""

  @doc "An agent's Markdown, made safe to post."
  def outbound(markdown) do
    markdown
    |> String.replace(~r/<!(here|channel|everyone)[^>]*>/, "@" <> @zwsp <> "\\1")
    |> String.replace(~r/<!subteam\^[^>]*>/, "@" <> @zwsp <> "group")
    |> String.replace(~r/(?<![\w@])@(here|channel|everyone)\b/, "@" <> @zwsp <> "\\1")
    |> truncate()
  end

  def limit, do: @limit

  defp truncate(text) when byte_size(text) <= @limit, do: text

  defp truncate(text) do
    cut = text |> binary_part(0, @limit) |> valid_prefix()

    # Close a code block the cut left open.
    fence = if rem(length(String.split(cut, "```")) - 1, 2) == 1, do: "\n```", else: ""
    cut <> fence <> "\n\n_(cut short: the rest is in the conversation in Bree)_"
  end

  defp valid_prefix(binary) do
    if String.valid?(binary),
      do: binary,
      else: valid_prefix(binary_part(binary, 0, byte_size(binary) - 1))
  end
end
