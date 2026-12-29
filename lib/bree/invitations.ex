defmodule Bree.Invitations do
  @moduledoc """
  Inviting people into an organization (ADR 0011). An invitation names an email;
  the person accepts it after signing in with an identity that verified that
  email. Each invitation has a link to share, which leads its holder through
  signing in to accepting; the link is only a way there, and the email must
  still match. No email is sent.
  """
  import Ecto.Query
  alias Bree.{Accounts, Audit, People, Repo, Scope}
  alias Bree.Auth.Secret
  alias Bree.Accounts.{Organization, Principal}
  alias Bree.Invitations.Invitation
  alias Bree.People.{User, UserEmail}

  @ttl_days 14

  @doc """
  Invites `email`. Only owners may. Inviting someone already invited is
  `:unchanged`. Either way the invitation gets a new link token, returned once:
  earlier links stop working.
  """
  def create(%Scope{org: org, principal: inviter}, attrs) do
    changeset =
      Invitation.changeset(%Invitation{}, Map.put_new(stringify(attrs), "role", "member"))

    email = Ecto.Changeset.get_field(changeset, :email)

    cond do
      inviter.role != "owner" ->
        {:error, :not_an_owner}

      not changeset.valid? ->
        {:error, changeset}

      member_with_email?(org, email) ->
        {:error, :already_member}

      existing = pending_in(org, email) ->
        {token, hash} = Secret.token("bi_")
        existing = existing |> Ecto.Changeset.change(token_hash: hash) |> Repo.update!()
        {:ok, existing, :unchanged, token}

      true ->
        {token, hash} = Secret.token("bi_")

        invitation =
          changeset
          |> Ecto.Changeset.change(
            org_id: org.id,
            invited_by_id: inviter.id,
            status: "pending",
            token_hash: hash,
            expires_at: DateTime.add(DateTime.utc_now(), @ttl_days, :day)
          )
          |> Repo.insert!()

        Audit.record!(org.id, "invitation.created",
          principal_id: inviter.id,
          subject: invitation,
          data: %{email: invitation.email, role: invitation.role}
        )

        {:ok, invitation, :created, token}
    end
  end

  @doc "The pending invitation a link's token opens, its organization and who sent it."
  def by_token(token) when is_binary(token) do
    hash = Secret.hash(token)
    now = DateTime.utc_now()

    Repo.system(fn ->
      Repo.one(
        from i in Invitation,
          join: o in Organization,
          on: o.id == i.org_id,
          join: p in Principal,
          on: p.id == i.invited_by_id,
          where: i.token_hash == ^hash and i.status == "pending" and i.expires_at > ^now,
          select: {i, o, p.name}
      )
    end)
    |> case do
      nil -> {:error, :invalid_link}
      {invitation, org, inviter} -> {:ok, invitation, org, inviter}
    end
  end

  def by_token(_), do: {:error, :invalid_link}

  @doc "Accepts the invitation a link opens, when it's addressed to one of the user's verified emails."
  def accept_link(%User{} = user, token) do
    with {:ok, invitation, org, _} <- by_token(token) do
      if invitation.email in People.emails(user),
        do: become_member(user, invitation, org),
        else: {:error, {:wrong_email, invitation.email}}
    end
  end

  defp stringify(attrs), do: Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

  defp member_with_email?(org, email) do
    Repo.system(fn ->
      Repo.exists?(
        from p in Principal,
          join: e in UserEmail,
          on: e.user_id == p.user_id,
          where: p.org_id == ^org.id and e.email == ^email and not is_nil(p.role)
      )
    end)
  end

  defp pending_in(org, email) do
    now = DateTime.utc_now()

    Repo.one(
      from i in Invitation,
        where:
          i.org_id == ^org.id and i.email == ^email and i.status == "pending" and
            i.expires_at > ^now
    )
  end

  def list(%Scope{org: org}) do
    Repo.all(
      from i in Invitation,
        where: i.org_id == ^org.id and i.status == "pending",
        order_by: i.inserted_at
    )
  end

  def revoke(%Scope{org: org, principal: principal}, id) do
    with "owner" <- principal.role || {:error, :not_an_owner},
         {:ok, id} <- Ecto.UUID.cast(id),
         %Invitation{status: "pending"} = inv <- Repo.get_by(Invitation, id: id, org_id: org.id) do
      inv = inv |> Ecto.Changeset.change(status: "revoked") |> Repo.update!()
      Audit.record!(org.id, "invitation.revoked", principal_id: principal.id, subject: inv)
      {:ok, inv}
    else
      {:error, _} = e -> e
      "member" -> {:error, :not_an_owner}
      _ -> {:error, :not_found}
    end
  end

  @doc "Whether any of these verified emails has a pending invitation, anywhere. For closed signup."
  def pending_for?(emails) do
    now = DateTime.utc_now()

    Repo.system(fn ->
      Repo.exists?(
        from i in Invitation,
          where: i.email in ^emails and i.status == "pending" and i.expires_at > ^now
      )
    end)
  end

  @doc "Pending invitations for the user's verified emails, with their organizations."
  def for_user(%User{} = user) do
    emails = People.emails(user)
    now = DateTime.utc_now()

    Repo.system(fn ->
      Repo.all(
        from i in Invitation,
          join: o in Organization,
          on: o.id == i.org_id,
          where: i.email in ^emails and i.status == "pending" and i.expires_at > ^now,
          order_by: i.inserted_at,
          select: {i, o}
      )
    end)
  end

  @doc "Accepts an invitation addressed to one of the user's verified emails, making them a member."
  def accept(%User{} = user, id) do
    case Enum.find(for_user(user), fn {i, _} -> i.id == id end) do
      nil -> {:error, :not_found}
      {invitation, org} -> become_member(user, invitation, org)
    end
  end

  defp become_member(user, invitation, org) do
    handle = People.preferred_handle(user)

    Repo.with_org(org.id, fn ->
      Repo.transact(fn ->
        principal =
          case Repo.get_by(Principal, org_id: org.id, user_id: user.id) do
            nil ->
              Repo.insert!(%Principal{
                org_id: org.id,
                kind: "human",
                handle: Accounts.unique_handle(org.id, handle),
                name: user.name,
                user_id: user.id,
                role: invitation.role
              })

            %Principal{role: nil} = vouched ->
              vouched |> Ecto.Changeset.change(role: invitation.role) |> Repo.update!()

            member ->
              member
          end

        invitation
        |> Ecto.Changeset.change(status: "accepted", accepted_by_id: principal.id)
        |> Repo.update!()

        Audit.record!(org.id, "invitation.accepted",
          principal_id: principal.id,
          user_id: user.id,
          subject: invitation
        )

        {:ok, {org, principal}}
      end)
    end)
  end
end
