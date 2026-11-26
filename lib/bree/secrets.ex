defmodule Bree.Secrets do
  @moduledoc """
  An organization's secrets (ADR 0012), sealed with its own data key, which the
  install keyring wraps. Values go in and never come back out through the API:
  `reveal/2` is for the credential endpoint that bree-egress calls, and nothing else.
  """
  import Ecto.Query
  alias Bree.{Audit, Repo, Scope}
  alias Bree.Secrets.{Cipher, Keyring, OrgKey, Secret}

  @name ~r/^[a-z0-9][a-z0-9._-]{0,62}$/

  @doc "Sets the secret `name` to `value`, replacing any earlier value."
  def put(%Scope{org: org, principal: principal}, name, kind, value)
      when is_binary(value) and value != "" do
    if name =~ @name do
      key = data_key!(org.id)
      sealed = Cipher.seal(key, value, aad(org.id, name))
      now = DateTime.utc_now()

      {1, [secret]} =
        Repo.insert_all(
          Secret,
          [
            %{
              id: UUIDv7.generate(),
              org_id: org.id,
              name: name,
              kind: kind,
              ciphertext: sealed,
              set_by_id: principal.id,
              inserted_at: now,
              updated_at: now
            }
          ],
          on_conflict: {:replace, [:kind, :ciphertext, :set_by_id, :updated_at]},
          conflict_target: [:org_id, :name],
          returning: true
        )

      Audit.record!(org.id, "secret.set",
        principal_id: principal.id,
        subject: secret,
        data: %{name: name, kind: kind}
      )

      {:ok, secret}
    else
      {:error, :invalid_name}
    end
  end

  def put(_scope, _name, _kind, _value), do: {:error, :empty}

  def delete(%Scope{org: org, principal: principal}, name) do
    case Repo.get_by(Secret, org_id: org.id, name: name) do
      nil ->
        {:error, :not_found}

      secret ->
        Repo.delete!(secret)

        Audit.record!(org.id, "secret.deleted",
          principal_id: principal.id,
          subject: secret,
          data: %{name: name}
        )

        {:ok, secret}
    end
  end

  @doc "The secret's metadata, without its value."
  def get(org_id, name), do: Repo.get_by(Secret, org_id: org_id, name: name)

  def list(%Scope{org: org}),
    do: Repo.all(from s in Secret, where: s.org_id == ^org.id, order_by: s.name)

  @doc "The secret's value. Only for injecting it at egress."
  def reveal(org_id, name) do
    with %Secret{} = secret <- get(org_id, name),
         %OrgKey{} = org_key <- Repo.get(OrgKey, org_id),
         {:ok, key} <- unwrap(org_key, org_id),
         {:ok, value} <- Cipher.open(key, secret.ciphertext, aad(org_id, name)) do
      {:ok, value, secret}
    else
      nil -> {:error, :not_found}
      :error -> {:error, :undecryptable}
    end
  end

  defp data_key!(org_id) do
    case Repo.get(OrgKey, org_id) do
      nil ->
        key = :crypto.strong_rand_bytes(32)
        keyring = Keyring.impl()

        Repo.insert!(
          %OrgKey{
            org_id: org_id,
            keyring: keyring.id(),
            wrapped_key: keyring.wrap(key, key_aad(org_id))
          },
          on_conflict: :nothing
        )

        # A concurrent first secret may have won the insert; use whichever key is stored.
        {:ok, key} = unwrap(Repo.get!(OrgKey, org_id), org_id)
        key

      org_key ->
        {:ok, key} = unwrap(org_key, org_id)
        key
    end
  end

  defp unwrap(%OrgKey{keyring: id, wrapped_key: wrapped}, org_id) do
    keyring = Keyring.impl()

    if keyring.id() == id,
      do: keyring.unwrap(wrapped, key_aad(org_id)),
      else:
        raise(
          "organization #{org_id}'s key is wrapped by keyring #{id}, but the install uses #{keyring.id()}"
        )
  end

  defp key_aad(org_id), do: "bree.org_key:" <> org_id
  defp aad(org_id, name), do: "bree.secret:" <> org_id <> ":" <> name
end
