defmodule Bree.People do
  @moduledoc """
  Users, their verified emails and sign-in identities (ADR 0011). These are
  global to the install, so every call here runs in system scope: it resolves
  who someone is before any organization is involved.
  """
  import Ecto.Query
  alias Bree.{Audit, Repo}
  alias Bree.Auth.SetupCodes
  alias Bree.People.{Identity, InstanceAdmin, User, UserEmail}

  @typedoc "What a sign-in provider says about a person. Only verified emails are included."
  @type identity_info :: %{
          provider: String.t(),
          subject: String.t(),
          login: String.t() | nil,
          name: String.t() | nil,
          emails: [String.t()]
        }

  def get_user(id), do: Repo.system(fn -> Repo.get(User, id) end)

  def emails(%User{id: id}) do
    Repo.system(fn ->
      Repo.all(
        from e in UserEmail, where: e.user_id == ^id, order_by: e.inserted_at, select: e.email
      )
    end)
  end

  def identities(%User{id: id}),
    do: Repo.system(fn -> Repo.all(from i in Identity, where: i.user_id == ^id) end)

  def instance_admin?(%User{id: id}),
    do: Repo.system(fn -> Repo.exists?(from a in InstanceAdmin, where: a.user_id == ^id) end)

  @doc """
  Signs a person in from a provider's identity. A known identity signs in its
  user. A new person gets a user only with a usable setup code or a pending
  invitation for one of their verified emails: signup is closed.
  """
  @spec sign_in(identity_info, keyword) ::
          {:ok, User.t(), :existing | :created}
          | {:error, :not_invited | :email_taken | :no_verified_email}
  def sign_in(%{provider: provider, subject: subject} = info, opts \\ []) do
    emails = info.emails |> Enum.map(&String.downcase/1) |> Enum.uniq()

    Repo.system(fn ->
      case Repo.get_by(Identity, provider: provider, subject: subject) do
        %Identity{} = identity -> {:ok, existing(identity, info, emails), :existing}
        nil -> sign_up(info, emails, opts)
      end
    end)
  end

  defp existing(identity, info, emails) do
    if info.login && info.login != identity.login,
      do: identity |> Ecto.Changeset.change(login: info.login) |> Repo.update!()

    add_emails(identity.user_id, emails)
    Repo.get!(User, identity.user_id)
  end

  defp sign_up(_info, [], _opts), do: {:error, :no_verified_email}

  defp sign_up(info, emails, opts) do
    cond do
      Repo.exists?(from e in UserEmail, where: e.email in ^emails) ->
        {:error, :email_taken}

      SetupCodes.usable?(opts[:setup_code_id]) or Bree.Invitations.pending_for?(emails) ->
        {:ok, user} =
          Repo.transact(fn ->
            user =
              %User{} |> User.changeset(%{name: display_name(info, emails)}) |> Repo.insert!()

            Repo.insert!(%Identity{
              user_id: user.id,
              provider: info.provider,
              subject: info.subject,
              login: info.login
            })

            add_emails(user.id, emails)
            {:ok, user}
          end)

        Audit.record!(nil, "user.created", user_id: user.id, data: %{provider: info.provider})
        {:ok, user, :created}

      true ->
        {:error, :not_invited}
    end
  end

  defp add_emails(user_id, emails) do
    now = DateTime.utc_now()

    Repo.insert_all(
      UserEmail,
      for(
        email <- emails,
        do: %{
          id: UUIDv7.generate(),
          user_id: user_id,
          email: email,
          verified_at: now,
          inserted_at: now,
          updated_at: now
        }
      ),
      on_conflict: :nothing,
      conflict_target: :email
    )
  end

  defp display_name(%{name: name}, _) when is_binary(name) and name != "", do: name
  defp display_name(%{login: login}, _) when is_binary(login) and login != "", do: login
  defp display_name(_, [email | _]), do: email |> String.split("@") |> hd()

  @doc """
  Links a provider identity to a user who is already signed in. An identity
  belongs to one user, and a user has one identity per provider.
  """
  @spec link_identity(Ecto.UUID.t(), identity_info) ::
          {:ok, Identity.t()} | {:error, :linked_to_someone_else | :other_account_linked}
  def link_identity(user_id, %{provider: provider, subject: subject} = info) do
    Repo.system(fn ->
      existing =
        Repo.one(from i in Identity, where: i.user_id == ^user_id and i.provider == ^provider)

      case Repo.get_by(Identity, provider: provider, subject: subject) do
        %Identity{user_id: ^user_id} = identity ->
          {:ok, identity |> Ecto.Changeset.change(login: info.login) |> Repo.update!()}

        %Identity{} ->
          {:error, :linked_to_someone_else}

        nil when existing != nil ->
          {:error, :other_account_linked}

        nil ->
          {:ok,
           Repo.insert!(%Identity{
             user_id: user_id,
             provider: provider,
             subject: subject,
             login: info.login
           })}
      end
    end)
  end

  @doc """
  The user behind a person an app vouches for, created without an invitation.
  A verified email in one of `domains` joins the user who holds it. Run inside
  a system transaction.
  """
  def vouched(provider, %{sub: subject, name: name, email: email}, domains) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      provider <> "/" <> subject
    ])

    identity = Repo.get_by(Identity, provider: provider, subject: subject)
    owner = email_owner(email, domains)

    cond do
      identity == nil and owner != nil and free?(owner, provider) ->
        Repo.insert!(%Identity{
          user_id: owner.id,
          provider: provider,
          subject: subject,
          login: name
        })

        owner

      identity == nil ->
        user =
          %User{} |> User.changeset(%{name: name || subject}) |> Repo.insert!()

        Repo.insert!(%Identity{
          user_id: user.id,
          provider: provider,
          subject: subject,
          login: name
        })

        user

      owner != nil and owner.id != identity.user_id ->
        case Bree.Apps.Merge.run(identity.user_id, owner.id) do
          :ok -> owner
          {:error, _} -> Repo.get!(User, identity.user_id)
        end

      true ->
        Repo.get!(User, identity.user_id)
    end
  end

  defp email_owner(nil, _domains), do: nil

  defp email_owner(email, domains) do
    with [local, domain] when local != "" <- String.split(email, "@"),
         true <- domain in domains do
      Repo.one(
        from u in User,
          join: e in UserEmail,
          on: e.user_id == u.id,
          where: e.email == ^email
      )
    else
      _ -> nil
    end
  end

  defp free?(%User{id: id}, provider),
    do: not Repo.exists?(from i in Identity, where: i.user_id == ^id and i.provider == ^provider)

  @doc "A handle to suggest for the user in an organization: their provider login, else their email's local part."
  def preferred_handle(%User{} = user) do
    login =
      user
      |> identities()
      |> Enum.reject(&String.starts_with?(&1.provider, "app:"))
      |> Enum.find_value(& &1.login)

    login || user |> emails() |> List.first("member") |> String.split("@") |> hd()
  end
end
