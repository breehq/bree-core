defmodule Bree.MCP.Authorizations do
  @moduledoc """
  People's authorizations at MCP servers (ADR 0018): the tokens, sealed with
  the organization's key, renewed when they've expired, and dropped when the
  person unlinks or the server's authorization server changes.
  """

  import Ecto.Query
  alias Bree.{Repo, Secrets}
  alias Bree.MCP.{Authorization, OAuth, Server}

  @doc "Stores the person's tokens at the server, replacing any before."
  def put(%Server{} = server, principal_id, tokens) do
    seal = fn kind, v ->
      v && Secrets.seal(server.org_id, purpose(server, principal_id, kind), v)
    end

    now = DateTime.utc_now()

    Repo.insert_all(
      Authorization,
      [
        %{
          id: UUIDv7.generate(),
          org_id: server.org_id,
          server_id: server.id,
          principal_id: principal_id,
          issuer: server.oauth["issuer"],
          access: seal.("access", tokens.access),
          access_expires_at: tokens.access_expires_at,
          refresh: seal.("refresh", tokens.refresh),
          inserted_at: now,
          updated_at: now
        }
      ],
      on_conflict: {:replace, [:issuer, :access, :access_expires_at, :refresh, :updated_at]},
      conflict_target: [:server_id, :principal_id]
    )

    :ok
  end

  @doc "The person's authorization at the server, if they linked one."
  def get(%Server{id: id}, principal_id),
    do: Repo.get_by(Authorization, server_id: id, principal_id: principal_id)

  @doc "Removes the person's authorization. Returns whether there was one."
  def delete(%Server{id: id}, principal_id) do
    {n, _} =
      Repo.delete_all(
        from a in Authorization, where: a.server_id == ^id and a.principal_id == ^principal_id
      )

    n > 0
  end

  @doc """
  A usable access token for the person, renewed when it has expired:
  `{:ok, token}`, `{:error, :not_linked}` when they must link (again), or
  `{:error, message}`.
  """
  def access(%Server{} = server, principal_id) do
    case usable(server, principal_id, row(server, principal_id)) do
      {:refresh, _} -> refresh(server, principal_id)
      other -> other
    end
  end

  @doc "Renews the person's tokens now, as after the server refused the access token."
  def renew(%Server{} = server, principal_id) do
    Repo.transact(fn ->
      row = row(server, principal_id, :lock)

      with %Authorization{refresh: sealed} when sealed != nil <- row,
           {:ok, token} <- open(server, principal_id, "refresh", sealed) do
        renewed(server, principal_id, token)
      else
        _ -> {:error, :not_linked}
      end
    end)
  end

  # A refresh token may work once, so the row is read again under a lock.
  defp refresh(server, principal_id) do
    Repo.transact(fn ->
      case usable(server, principal_id, row(server, principal_id, :lock)) do
        {:refresh, token} -> renewed(server, principal_id, token)
        other -> other
      end
    end)
  end

  defp renewed(server, principal_id, refresh_token) do
    case OAuth.refresh(server, client_secret(server), refresh_token) do
      {:ok, tokens} ->
        :ok = put(server, principal_id, %{tokens | refresh: tokens.refresh || refresh_token})
        {:ok, tokens.access}

      {:error, :expired} ->
        delete(server, principal_id)
        {:error, :not_linked}

      {:error, message} ->
        {:error, message}
    end
  end

  defp row(server, principal_id, lock \\ nil) do
    q =
      from a in Authorization,
        where: a.server_id == ^server.id and a.principal_id == ^principal_id

    Repo.one(if lock, do: lock(q, "FOR UPDATE"), else: q)
  end

  defp usable(server, principal_id, row) do
    soon = DateTime.add(DateTime.utc_now(), 60)

    cond do
      row == nil or row.issuer != server.oauth["issuer"] ->
        {:error, :not_linked}

      row.access_expires_at == nil or DateTime.after?(row.access_expires_at, soon) ->
        with :error <- open(server, principal_id, "access", row.access), do: {:error, :not_linked}

      row.refresh != nil ->
        case open(server, principal_id, "refresh", row.refresh) do
          {:ok, token} -> {:refresh, token}
          _ -> {:error, :not_linked}
        end

      true ->
        {:error, :not_linked}
    end
  end

  defp open(server, principal_id, kind, sealed) do
    case Secrets.unseal(server.org_id, purpose(server, principal_id, kind), sealed) do
      {:ok, v} -> {:ok, v}
      _ -> :error
    end
  end

  @doc "Bree's client secret at the server's authorization server, if it has one."
  def client_secret(%Server{client_secret: nil}), do: nil

  def client_secret(%Server{} = s) do
    case Secrets.unseal(s.org_id, "mcp_client_secret:" <> s.id, s.client_secret) do
      {:ok, v} -> v
      _ -> nil
    end
  end

  defp purpose(server, principal_id, kind),
    do: Enum.join(["mcp_authorization", server.id, principal_id, kind], ":")
end
