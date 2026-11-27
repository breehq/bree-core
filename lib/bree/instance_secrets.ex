defmodule Bree.InstanceSecrets do
  @moduledoc """
  The install's own secrets, such as a git provider app's private key (ADR 0017),
  sealed by the install keyring (ADR 0012). Values never leave through the API.
  """
  alias Bree.Repo
  alias Bree.InstanceSecrets.Secret
  alias Bree.Secrets.Keyring

  @name ~r/^[a-z0-9][a-z0-9._-]{0,127}$/

  def put(name, value, user_id) when is_binary(value) and value != "" do
    true = name =~ @name
    keyring = Keyring.impl()
    now = DateTime.utc_now()

    Repo.system(fn ->
      Repo.insert_all(
        Secret,
        [
          %{
            name: name,
            keyring: keyring.id(),
            ciphertext: keyring.wrap(value, aad(name)),
            set_by_id: user_id,
            inserted_at: now,
            updated_at: now
          }
        ],
        on_conflict: {:replace, [:keyring, :ciphertext, :set_by_id, :updated_at]},
        conflict_target: :name
      )
    end)

    :ok
  end

  @spec reveal(String.t()) :: {:ok, binary} | {:error, :not_found | :undecryptable}
  def reveal(name) do
    keyring = Keyring.impl()
    keyring_id = keyring.id()

    case Repo.system(fn -> Repo.get(Secret, name) end) do
      nil ->
        {:error, :not_found}

      %Secret{keyring: id, ciphertext: ct} when id == keyring_id ->
        with :error <- keyring.unwrap(ct, aad(name)), do: {:error, :undecryptable}

      %Secret{} ->
        {:error, :undecryptable}
    end
  end

  defp aad(name), do: "bree.instance_secret:" <> name
end
