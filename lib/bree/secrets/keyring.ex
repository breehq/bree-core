defmodule Bree.Secrets.Keyring do
  @moduledoc """
  Wraps organizations' data keys (ADR 0012). The install configures one keyring;
  `Bree.Secrets.Keyring.Local` uses a key file, and cloud KMS keyrings implement
  the same callbacks.
  """

  @callback id() :: String.t()
  @callback wrap(key :: binary, aad :: binary) :: binary
  @callback unwrap(wrapped :: binary, aad :: binary) :: {:ok, binary} | :error

  def impl, do: Application.fetch_env!(:bree, __MODULE__)[:impl]
end
