defmodule Bree.Accounts do
  @moduledoc "Organizations and principals."

  import Ecto.Query
  alias Bree.Repo
  alias Bree.Scope
  alias Bree.Accounts.{Organization, Principal}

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
