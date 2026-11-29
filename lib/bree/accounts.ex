defmodule Bree.Accounts do
  @moduledoc "Organizations and principals."

  import Ecto.Query
  alias Bree.Repo
  alias Bree.Accounts.{Organization, Principal}

  def get_organization_by_slug(slug),
    do: Repo.system(fn -> Repo.get_by(Organization, slug: slug) end)

  def get_organization(id), do: Repo.system(fn -> Repo.get(Organization, id) end)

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
