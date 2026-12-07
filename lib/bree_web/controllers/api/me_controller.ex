defmodule BreeWeb.Api.MeController do
  @moduledoc "The signed-in person: who they are, where they're a member, their invitations and sessions."
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.{Invitations, Organizations, People}
  alias Bree.Auth.Sessions
  alias BreeWeb.Api.{Errors, JSON}

  plug :require_scope, "write" when action in [:accept_invitation, :revoke_session]

  def show(conn, _params) do
    %{user: user, session: session} = conn.assigns.auth

    json(conn, %{
      user: JSON.render(user),
      emails: People.emails(user),
      identities: for(i <- People.identities(user), do: %{provider: i.provider, login: i.login}),
      instance_admin: People.instance_admin?(user),
      memberships: Enum.map(Organizations.memberships(user), &JSON.membership/1),
      session: JSON.render(session),
      # Where browsers reach this server, which may not be where the CLI reaches it.
      web_url: BreeWeb.URLs.base(conn)
    })
  end

  def invitations(conn, _params) do
    invitations =
      for {i, org} <- Invitations.for_user(conn.assigns.auth.user),
          do: Map.put(JSON.render(i), :organization, %{slug: org.slug, name: org.name})

    json(conn, %{invitations: invitations})
  end

  def accept_invitation(conn, %{"id" => id}) do
    case Invitations.accept(conn.assigns.auth.user, id) do
      {:ok, membership} ->
        json(conn, %{membership: JSON.membership(membership), result: "accepted"})

      {:error, :not_found} ->
        Errors.send_error(conn, 404, "not_found", "no pending invitation #{id} for your emails")
    end
  end

  def sessions(conn, _params) do
    current = conn.assigns.auth.session.id

    sessions =
      for s <- Sessions.list(conn.assigns.auth.user),
          do: Map.put(JSON.render(s), :current, s.id == current)

    json(conn, %{sessions: sessions})
  end

  def revoke_session(conn, %{"id" => id}) do
    case Sessions.revoke(conn.assigns.auth.user, id) do
      {:ok, s} -> json(conn, %{session: JSON.render(s), result: "revoked"})
      {:error, :not_found} -> Errors.send_error(conn, 404, "not_found", "no active session #{id}")
    end
  end
end
