defmodule Bree.Auth.Sessions do
  @moduledoc """
  A user's signed-in clients (ADR 0011). Each session holds a short-lived access
  token and a refresh token that rotates on every use. Presenting a refresh token
  that was already rotated away revokes the session: someone else has a copy.
  """
  import Ecto.Query
  alias Bree.{Audit, Repo}
  alias Bree.Auth.{Secret, UserSession}
  alias Bree.People.User

  @access_ttl 3_600
  @refresh_ttl 30 * 86_400
  @access_prefix "bree_at_"
  @refresh_prefix "bree_rt_"

  def access_ttl, do: @access_ttl
  def access_token?(token), do: is_binary(token) and String.starts_with?(token, @access_prefix)

  @doc "Starts a session. Returns the session and its tokens; the plaintext tokens exist only here."
  def create(user_id, client_label, scopes) do
    {access, access_hash} = Secret.token(@access_prefix)
    {refresh, refresh_hash} = Secret.token(@refresh_prefix)
    now = DateTime.utc_now()

    session =
      Repo.system(fn ->
        session =
          Repo.insert!(%UserSession{
            user_id: user_id,
            client_label: client_label,
            scopes: scopes,
            access_hash: access_hash,
            access_expires_at: DateTime.add(now, @access_ttl),
            refresh_hash: refresh_hash,
            refresh_expires_at: DateTime.add(now, @refresh_ttl)
          })

        Audit.record!(nil, "session.created",
          user_id: user_id,
          subject: session,
          data: %{client: client_label, scopes: scopes}
        )

        session
      end)

    {:ok, session, tokens(access, refresh, scopes)}
  end

  defp tokens(access, refresh, scopes),
    do: %{
      access_token: access,
      refresh_token: refresh,
      token_type: "Bearer",
      expires_in: @access_ttl,
      scope: Enum.join(scopes, " ")
    }

  @doc "The live session and user behind an access token."
  def authenticate(token) do
    hash = Secret.hash(token)
    now = DateTime.utc_now()

    Repo.system(fn ->
      query =
        from s in UserSession,
          join: u in User,
          on: u.id == s.user_id,
          where: s.access_hash == ^hash and is_nil(s.revoked_at) and s.access_expires_at > ^now,
          select: {s, u}

      case Repo.one(query) do
        {session, user} ->
          Repo.update_all(from(s in UserSession, where: s.id == ^session.id),
            set: [last_used_at: now]
          )

          {:ok, session, user}

        nil ->
          :error
      end
    end)
  end

  @doc "Exchanges a refresh token for a new token pair."
  def refresh(token) do
    hash = Secret.hash(token)
    now = DateTime.utc_now()

    Repo.system(fn ->
      cond do
        session =
            Repo.one(from s in UserSession, where: s.refresh_hash == ^hash, lock: "FOR UPDATE") ->
          rotate(session, now)

        session = Repo.one(from s in UserSession, where: s.previous_refresh_hash == ^hash) ->
          revoke!(session, "refresh_token_reused")
          {:error, :invalid_grant}

        true ->
          {:error, :invalid_grant}
      end
    end)
  end

  defp rotate(%UserSession{revoked_at: nil} = session, now) do
    if DateTime.compare(session.refresh_expires_at, now) == :gt do
      {access, access_hash} = Secret.token(@access_prefix)
      {refresh, refresh_hash} = Secret.token(@refresh_prefix)

      session
      |> Ecto.Changeset.change(
        access_hash: access_hash,
        access_expires_at: DateTime.add(now, @access_ttl),
        previous_refresh_hash: session.refresh_hash,
        refresh_hash: refresh_hash,
        refresh_expires_at: DateTime.add(now, @refresh_ttl),
        last_used_at: now
      )
      |> Repo.update!()

      {:ok, tokens(access, refresh, session.scopes)}
    else
      {:error, :invalid_grant}
    end
  end

  defp rotate(_revoked, _now), do: {:error, :invalid_grant}

  def list(%User{id: user_id}) do
    now = DateTime.utc_now()

    Repo.system(fn ->
      Repo.all(
        from s in UserSession,
          where: s.user_id == ^user_id and is_nil(s.revoked_at) and s.refresh_expires_at > ^now,
          order_by: [desc: s.inserted_at]
      )
    end)
  end

  @doc "Revokes one of the user's sessions."
  def revoke(%User{id: user_id}, session_id) do
    with {:ok, id} <- Ecto.UUID.cast(session_id),
         %UserSession{revoked_at: nil} = s <-
           Repo.system(fn -> Repo.get_by(UserSession, id: id, user_id: user_id) end) do
      {:ok, revoke!(s, "revoked")}
    else
      _ -> {:error, :not_found}
    end
  end

  @doc "Revokes the session holding `token` (access or refresh). Unknown tokens are fine (RFC 7009)."
  def revoke_token(token) do
    hash = Secret.hash(token)

    Repo.system(fn ->
      case Repo.one(
             from s in UserSession,
               where: (s.access_hash == ^hash or s.refresh_hash == ^hash) and is_nil(s.revoked_at)
           ) do
        nil -> :ok
        session -> revoke!(session, "signed_out") && :ok
      end
    end)
  end

  defp revoke!(session, reason) do
    Repo.system(fn ->
      session = session |> Ecto.Changeset.change(revoked_at: DateTime.utc_now()) |> Repo.update!()

      Audit.record!(nil, "session.revoked",
        user_id: session.user_id,
        subject: session,
        data: %{reason: reason}
      )

      session
    end)
  end
end
