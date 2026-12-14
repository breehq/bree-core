defmodule Bree.Network.Host do
  @moduledoc """
  Host patterns in network rules (ADR 0033), in the syntax Substrate's egress
  gateway matches: a DNS name, a name with `*` as its whole leftmost label
  (`*.example.com`, exactly one label), or `*` for every name. Names need at
  least two labels (a wildcard's base may be one, as in `*.com`), and names under suffixes that resolve inside a cluster or a
  private network are refused: the egress gateway would reach them.
  """

  @name ~r/^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]([a-z0-9-]{0,61}[a-z0-9])?$/
  @tld ~r/^[a-z]([a-z0-9-]{0,61}[a-z0-9])?$/
  @reserved ~w(localhost local internal svc arpa lan home corp intranet)

  @doc "The pattern, lowercased, or why it isn't one."
  @spec normalize(term) :: {:ok, String.t()} | {:error, String.t()}
  def normalize("*"), do: {:ok, "*"}

  def normalize(pattern) when is_binary(pattern) do
    p = String.downcase(pattern)
    name = String.replace_prefix(p, "*.", "")

    cond do
      not (byte_size(name) <= 253 and (name =~ @name or (name != p and name =~ @tld))) ->
        {:error,
         "#{inspect(pattern)} isn't a host: give a name such as api.example.com, a wildcard such as *.example.com, or *"}

      reserved?(name) ->
        {:error,
         "#{pattern} is under .#{List.last(String.split(name, "."))}, which names hosts inside the cluster or a private network"}

      true ->
        {:ok, p}
    end
  end

  def normalize(other), do: {:error, "#{inspect(other)} isn't a host"}

  defp reserved?(name), do: List.last(String.split(name, ".")) in @reserved

  @doc "Whether the pattern is `*`, every host."
  def open?(pattern), do: pattern == "*"

  @doc "Whether the pattern is a wildcard."
  def wildcard?(pattern), do: pattern == "*" or String.starts_with?(pattern, "*.")

  @doc """
  Whether `pattern` names more than one domain's hosts: `*`, or a wildcard
  over a single label such as `*.com`.
  """
  def broad?("*"), do: true
  def broad?("*." <> base), do: not String.contains?(base, ".")
  def broad?(_), do: false

  @doc """
  Whether `outer` allows everything `inner` names, as the gateway matches:
  `*` covers everything, a pattern covers itself, and `*.example.com` covers
  names one label deeper, never `example.com` or `a.b.example.com`.
  """
  def covers?("*", _inner), do: true
  def covers?(same, same), do: true

  def covers?("*." <> base, inner) do
    not wildcard?(inner) and
      case String.split(inner, ".", parts: 2) do
        [_label, ^base] -> true
        _ -> false
      end
  end

  def covers?(_outer, _inner), do: false

  @doc "Whether any of `patterns` covers `inner`."
  def covered?(patterns, inner), do: Enum.any?(patterns, &covers?(&1, inner))
end
