defmodule Bree.Secrets.Keyring.Local do
  @moduledoc """
  A keyring backed by one install key: 32 random bytes, base64-encoded, in the
  file at `key_file`. Losing the file loses every organization's secrets.
  """
  @behaviour Bree.Secrets.Keyring

  alias Bree.Secrets.Cipher

  @impl true
  def id, do: "local"

  @impl true
  def wrap(key, aad), do: Cipher.seal(install_key(), key, aad)

  @impl true
  def unwrap(wrapped, aad), do: Cipher.open(install_key(), wrapped, aad)

  defp install_key do
    path = Application.fetch_env!(:bree, Bree.Secrets.Keyring)[:key_file]

    case path |> File.read!() |> String.trim() |> Base.decode64() do
      {:ok, <<key::binary-size(32)>>} -> key
      _ -> raise "the install key in #{path} must be 32 bytes, base64-encoded"
    end
  end
end
