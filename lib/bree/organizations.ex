defmodule Bree.Organizations do
  @moduledoc """
  Creating organizations and resolving a user's memberships (ADR 0009, 0011).
  A membership is a human principal that belongs to a user and has a role; one
  without a role came in through a connected app (ADR 0039) and isn't a member.
  """
  import Ecto.Query
  alias Bree.{Accounts, Audit, People, Repo, Scope}
  alias Bree.Accounts.{Organization, Principal}
  alias Bree.People.User

  @doc """
  Creates an organization with `user` as its owner. Only instance admins may.
  Creating one that exists, with the same slug and as its member, is `:unchanged`.
  """
  @spec create(User.t(), map) ::
          {:ok, Organization.t(), :created | :unchanged} | {:error, atom | Ecto.Changeset.t()}
  def create(%User{} = user, attrs) do
    slug = attrs["slug"] || attrs[:slug]

    cond do
      not People.instance_admin?(user) ->
        {:error, :not_instance_admin}

      org = slug && Accounts.get_organization_by_slug(slug) ->
        if membership(user, org), do: {:ok, org, :unchanged}, else: {:error, :slug_taken}

      true ->
        insert(user, attrs)
    end
  end

  defp insert(user, attrs) do
    changeset =
      Organization.changeset(%Organization{}, %{
        name: attrs["name"] || attrs[:name],
        slug: attrs["slug"] || attrs[:slug],
        atespace: "bree-" <> to_string(attrs["slug"] || attrs[:slug])
      })

    handle = People.preferred_handle(user)

    Repo.system(fn ->
      Repo.transact(fn ->
        with {:ok, org} <- Repo.insert(changeset) do
          Repo.insert!(%Principal{org_id: org.id, kind: "bree", handle: "bree", name: "Bree"})
          Bree.Network.put_defaults(org.id)

          owner =
            Repo.insert!(%Principal{
              org_id: org.id,
              kind: "human",
              handle: Accounts.unique_handle(org.id, handle),
              name: user.name,
              user_id: user.id,
              role: "owner"
            })

          Audit.record!(org.id, "organization.created",
            principal_id: owner.id,
            user_id: user.id,
            subject: org
          )

          {:ok, org}
        end
      end)
    end)
    |> case do
      {:ok, org} ->
        # A runtime that can't start records why; the organization exists either way.
        Bree.Runtimes.ensure(org)
        {:ok, org, :created}

      {:error, %Ecto.Changeset{} = cs} ->
        {:error, cs}
    end
  end

  @doc "The user's memberships, with their organizations."
  def memberships(%User{id: user_id}) do
    Repo.system(fn ->
      Repo.all(
        from p in Principal,
          join: o in Organization,
          on: o.id == p.org_id,
          where: p.user_id == ^user_id and not is_nil(p.role),
          order_by: o.name,
          select: {o, p}
      )
    end)
  end

  @doc "The user's membership of `org`: their principal, if it has a role, else nil."
  def membership(%User{id: user_id}, %Organization{id: org_id}) do
    Repo.system(fn ->
      Repo.one(
        from p in Principal,
          where: p.org_id == ^org_id and p.user_id == ^user_id and not is_nil(p.role)
      )
    end)
  end

  @doc "Resolves the organization a user's request names (by slug) to a scope, if they're a member."
  def scope_for(%User{} = user, slug) when is_binary(slug) do
    with %Organization{} = org <- Accounts.get_organization_by_slug(slug),
         %Principal{} = principal <- membership(user, org) do
      {:ok, Scope.new(org, principal)}
    else
      _ -> {:error, :not_a_member}
    end
  end

  @doc "The organization's members: its human principals with a role."
  def members(%Scope{org: org}) do
    Repo.all(
      from p in Principal,
        where: p.org_id == ^org.id and p.kind == "human" and not is_nil(p.role),
        order_by: p.handle
    )
  end
end
