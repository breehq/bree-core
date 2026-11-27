defmodule Bree.Git.UserTokens do
  @moduledoc """
  The tokens a person's linked provider account gave Bree (ADR 0017), sealed by
  the install keyring. They act as that person, so only the core uses them, and
  only for that person's own actions.
  """
  import Ecto.Query
  alias Bree.Repo
  alias Bree.Git.UserToken
  alias Bree.Secrets.Keyring

  @type tokens :: %{
          access: String.t(),
          access_expires_at: DateTime.t() | nil,
          refresh: String.t() | nil,
          refresh_expires_at: DateTime.t() | nil
        }

  @spec put(Ecto.UUID.t(), module, tokens) :: :ok
  def put(user_id, provider, tokens) do
    keyring = Keyring.impl()
    host = provider.host()
    now = DateTime.utc_now()
    seal = fn kind, v -> v && keyring.wrap(v, aad(user_id, provider.id(), host, kind)) end

    Repo.system(fn ->
      Repo.insert_all(
        UserToken,
        [
          %{
            id: UUIDv7.generate(),
            user_id: user_id,
            provider: provider.id(),
            host: host,
            keyring: keyring.id(),
            access: seal.("access", tokens.access),
            access_expires_at: tokens.access_expires_at,
            refresh: seal.("refresh", tokens.refresh),
            refresh_expires_at: tokens.refresh_expires_at,
            inserted_at: now,
            updated_at: now
          }
        ],
        on_conflict:
          {:replace,
           [:keyring, :access, :access_expires_at, :refresh, :refresh_expires_at, :updated_at]},
        conflict_target: [:user_id, :provider, :host]
      )
    end)

    :ok
  end

  @doc """
  A usable access token for the person at the provider, refreshed when it has
  expired. `:not_linked` means they have to link their account again.
  """
  @spec access(Ecto.UUID.t(), module) :: {:ok, String.t()} | {:error, :not_linked | String.t()}
  def access(user_id, provider) do
    keyring = Keyring.impl()
    host = provider.host()

    row =
      Repo.system(fn ->
        Repo.one(
          from t in UserToken,
            where: t.user_id == ^user_id and t.provider == ^provider.id() and t.host == ^host
        )
      end)

    open = fn kind, v -> keyring.unwrap(v, aad(user_id, provider.id(), host, kind)) end
    soon = DateTime.add(DateTime.utc_now(), 60)

    cond do
      row == nil or row.keyring != keyring.id() ->
        {:error, :not_linked}

      row.access_expires_at == nil or DateTime.after?(row.access_expires_at, soon) ->
        with :error <- open.("access", row.access), do: {:error, :not_linked}

      row.refresh != nil and
          (row.refresh_expires_at == nil or DateTime.after?(row.refresh_expires_at, soon)) ->
        with {:ok, refresh} <- open.("refresh", row.refresh) || {:error, :not_linked},
             {:ok, tokens} <- provider.refresh_user_token(refresh) do
          :ok = put(user_id, provider, tokens)
          {:ok, tokens.access}
        else
          :error -> {:error, :not_linked}
          {:error, :expired} -> {:error, :not_linked}
          other -> other
        end

      true ->
        {:error, :not_linked}
    end
  end

  defp aad(user_id, provider, host, kind),
    do: Enum.join(["bree.user_token", user_id, provider, host, kind], ":")
end
