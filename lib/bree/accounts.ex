defmodule Bree.Accounts do
  @moduledoc "Organizations, principals and API tokens."

  import Ecto.Query
  alias Bree.Repo
  alias Bree.Scope
  alias Bree.Accounts.{ApiToken, Organization, Principal}

  @token_prefix "bree_"

  def create_organization(attrs) do
    Repo.system(fn -> %Organization{} |> Organization.changeset(attrs) |> Repo.insert() end)
  end

  def get_organization_by_slug(slug),
    do: Repo.system(fn -> Repo.get_by(Organization, slug: slug) end)

  def create_principal(%Organization{id: org_id}, attrs) do
    %Principal{org_id: org_id} |> Principal.changeset(attrs) |> Repo.insert()
  end

  def get_principal!(%Scope{org: org}, id), do: Repo.get_by!(Principal, id: id, org_id: org.id)

  def get_principal_by_handle(%Organization{id: org_id}, handle),
    do: Repo.get_by(Principal, org_id: org_id, handle: handle)

  @doc "Bree's own principal in the organization, for work she does autonomously."
  def bree_principal!(%Organization{} = org) do
    case get_principal_by_handle(org, "bree") do
      nil ->
        {:ok, p} = create_principal(org, %{kind: "bree", handle: "bree", name: "Bree"})
        p

      p ->
        p
    end
  end

  @doc "Issues an API token for a principal. Returns the plaintext once; only its hash is stored."
  def issue_api_token(%Principal{} = principal, name) do
    token = @token_prefix <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    {:ok, _} =
      Repo.insert(%ApiToken{
        org_id: principal.org_id,
        principal_id: principal.id,
        name: name,
        token_hash: hash(token)
      })

    {:ok, token}
  end

  @doc "Resolves a bearer token to a scope, or `:error`."
  def scope_for_token(@token_prefix <> _ = token),
    do: Repo.system(fn -> resolve_token(token) end)

  def scope_for_token(_), do: :error

  defp resolve_token(token) do
    query =
      from t in ApiToken,
        join: p in Principal,
        on: p.id == t.principal_id,
        join: o in Organization,
        on: o.id == t.org_id and p.org_id == o.id,
        where: t.token_hash == ^hash(token),
        select: {t, o, p}

    case Repo.one(query) do
      {t, org, principal} ->
        Repo.update_all(from(x in ApiToken, where: x.id == ^t.id),
          set: [last_used_at: DateTime.utc_now()]
        )

        {:ok, Scope.new(org, principal)}

      nil ->
        :error
    end
  end

  defp hash(token), do: :crypto.hash(:sha256, token)

  @doc "A free handle in the organization based on `base`. `bree` is Bree's own."
  def unique_handle(org_id, base) do
    base =
      base
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9._-]/, "-")
      |> String.trim_leading("-")
      |> String.slice(0, 50)
      |> case do
        "" -> "member"
        "bree" -> "bree-member"
        b -> b
      end

    taken =
      Repo.all(
        from p in Principal,
          where: p.org_id == ^org_id and like(p.handle, ^"#{base}%"),
          select: p.handle
      )
      |> MapSet.new()

    Stream.iterate(1, &(&1 + 1))
    |> Stream.map(fn
      1 -> base
      n -> "#{base}-#{n}"
    end)
    |> Enum.find(&(not MapSet.member?(taken, &1)))
  end
end
