defmodule Bree.Auth.Secret do
  @moduledoc "Random secrets and the hashes stored in their place. Plaintext is never stored."

  # No vowels or look-alikes: user codes are read aloud and typed (RFC 8628 §6.1).
  @alphabet ~c"BCDFGHJKLMNPQRSTVWXZ"

  @doc "A prefixed, URL-safe random token and its hash."
  def token(prefix) do
    token = prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    {token, hash(token)}
  end

  def hash(secret), do: :crypto.hash(:sha256, secret)

  @doc "A human-typable code of `groups` groups of four letters, such as `BCDF-GHJK`."
  def code(groups) do
    for _ <- 1..groups do
      for _ <- 1..4, into: "", do: <<Enum.random(@alphabet)>>
    end
    |> Enum.join("-")
  end

  @doc "Normalizes a typed code: case, spaces and dashes don't matter."
  def normalize_code(code) when is_binary(code) do
    code
    |> String.upcase()
    |> String.replace(~r/[^A-Z]/, "")
    |> String.graphemes()
    |> Enum.chunk_every(4)
    |> Enum.map_join("-", &Enum.join/1)
  end

  def normalize_code(_), do: ""
end
