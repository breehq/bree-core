defmodule Bree.Secrets.Cipher do
  @moduledoc "AES-256-GCM with associated data. Sealed: a 12-byte IV, a 16-byte tag, then the ciphertext."

  @aead :aes_256_gcm

  def seal(<<key::binary-size(32)>>, plaintext, aad) do
    iv = :crypto.strong_rand_bytes(12)
    {ct, tag} = :crypto.crypto_one_time_aead(@aead, key, iv, plaintext, aad, 16, true)
    iv <> tag <> ct
  end

  def open(
        <<key::binary-size(32)>>,
        <<iv::binary-size(12), tag::binary-size(16), ct::binary>>,
        aad
      ) do
    case :crypto.crypto_one_time_aead(@aead, key, iv, ct, aad, tag, false) do
      :error -> :error
      plaintext -> {:ok, plaintext}
    end
  end

  def open(_key, _sealed, _aad), do: :error
end
