defmodule Bree.Apps.Links do
  @moduledoc """
  One-use links (ADR 0039) by which a person an app vouched for joins that
  identity to the Bree user they sign in as.
  """

  import Ecto.Query
  alias Bree.{Audit, Repo}
  alias Bree.Accounts.Organization
  alias Bree.Apps.{App, Link, Merge}
  alias Bree.Auth.Secret
  alias Bree.People.{Identity, User}

  @ttl 600
  @prefix "bree_al_"

  @doc "A link for the token's person, good for ten minutes. The token exists only here."
  def create(%{principal: %{kind: "human", user_id: user_id}, app: app, org: org})
      when is_binary(user_id) do
    Repo.system(fn ->
      if Merge.app_only?(user_id) do
        {token, hash} = Secret.token(@prefix)

        Repo.insert!(%Link{
          org_id: org.id,
          app_id: app.id,
          user_id: user_id,
          token_hash: hash,
          expires_at: DateTime.add(DateTime.utc_now(), @ttl)
        })

        {:ok, token, @ttl}
      else
        {:error, :already_linked}
      end
    end)
  end

  def create(_auth), do: {:error, :not_a_person}

  @doc "The app, organization and identity a live link would join."
  def pending(token) when is_binary(token) do
    Repo.system(fn ->
      case Repo.one(live(token)) do
        nil ->
          {:error, :invalid_link}

        {link, app, org} ->
          identity =
            Repo.one(
              from i in Identity,
                where: i.user_id == ^link.user_id and i.provider == ^("app:" <> app.name)
            )

          if identity,
            do: {:ok, %{app: app, org: org, identity: identity}},
            else: {:error, :invalid_link}
      end
    end)
  end

  def pending(_), do: {:error, :invalid_link}

  @doc "Merges the link's user into the signed-in one and spends the link."
  def confirm(token, %User{} = user) do
    Repo.system(fn ->
      Repo.transact(fn ->
        Repo.one(from l in Link, where: l.token_hash == ^Secret.hash(token), lock: "FOR UPDATE")

        with {link, app, org} <- Repo.one(live(token)) || :invalid,
             :ok <- Merge.run(link.user_id, user.id) do
          link |> Ecto.Changeset.change(used_at: DateTime.utc_now()) |> Repo.update!()

          Audit.record!(nil, "identity.linked",
            user_id: user.id,
            subject: app,
            data: %{provider: "app:" <> app.name}
          )

          {:ok, %{app: app, org: org}}
        else
          :invalid -> {:error, :invalid_link}
          {:error, reason} -> {:error, reason}
        end
      end)
    end)
  end

  defp live(token) do
    hash = Secret.hash(token)
    now = DateTime.utc_now()

    from l in Link,
      join: a in App,
      on: a.id == l.app_id,
      join: o in Organization,
      on: o.id == l.org_id,
      where:
        l.token_hash == ^hash and is_nil(l.used_at) and l.expires_at > ^now and
          is_nil(a.disabled_at),
      select: {l, a, o}
  end
end
