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
    case usable(user_id, provider, row(user_id, provider)) do
      {:refresh, _token} -> refresh(user_id, provider)
      result -> result
    end
  end

  # A refresh token works once, so the row is read again under a lock: whoever
  # waited for a refresh finds the tokens it brought.
  defp refresh(user_id, provider) do
    Repo.system(fn ->
      Repo.transact(fn ->
        case usable(user_id, provider, row(user_id, provider, :lock)) do
          {:refresh, token} ->
            case provider.refresh_user_token(token) do
              {:ok, tokens} ->
                :ok = put(user_id, provider, tokens)
                {:ok, tokens.access}

              {:error, :expired} ->
                {:error, :not_linked}

              other ->
                other
            end

          result ->
            result
        end
      end)
    end)
  end

  defp row(user_id, provider, lock \\ nil) do
    query =
      from t in UserToken,
        where:
          t.user_id == ^user_id and t.provider == ^provider.id() and t.host == ^provider.host()

    query = if lock, do: lock(query, "FOR UPDATE"), else: query
    Repo.system(fn -> Repo.one(query) end)
  end

  # The access token, `{:refresh, refresh_token}` when it has expired and can
  # be renewed, or `:not_linked`.
  defp usable(user_id, provider, row) do
    keyring = Keyring.impl()
    open = fn kind, v -> keyring.unwrap(v, aad(user_id, provider.id(), provider.host(), kind)) end
    soon = DateTime.add(DateTime.utc_now(), 60)

    cond do
      row == nil or row.keyring != keyring.id() ->
        {:error, :not_linked}

      row.access_expires_at == nil or DateTime.after?(row.access_expires_at, soon) ->
        with :error <- open.("access", row.access), do: {:error, :not_linked}

      row.refresh != nil and
          (row.refresh_expires_at == nil or DateTime.after?(row.refresh_expires_at, soon)) ->
        case open.("refresh", row.refresh) do
          {:ok, token} -> {:refresh, token}
          _ -> {:error, :not_linked}
        end

      true ->
        {:error, :not_linked}
    end
  end

  defp aad(user_id, provider, host, kind),
    do: Enum.join(["bree.user_token", user_id, provider, host, kind], ":")
end
