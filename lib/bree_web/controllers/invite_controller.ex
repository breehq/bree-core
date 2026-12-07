defmodule BreeWeb.InviteController do
  @moduledoc """
  An invitation's link (ADR 0011): it shows the invitation, sends its holder to
  sign in, and accepts it once they're signed in with an identity that verified
  the invited email.
  """
  use BreeWeb, :controller

  alias Bree.{Invitations, People, Repo, Slack}
  alias BreeWeb.{Pages, SignInController, URLs}

  def show(conn, %{"token" => token}) do
    case Invitations.by_token(token) do
      {:ok, invitation, org, inviter} ->
        user = SignInController.current_user(conn)

        Pages.render(conn, :invite, "Invitation", %{
          org: org,
          inviter: inviter,
          invitation: invitation,
          token: token,
          user: user,
          matches: user != nil and invitation.email in People.emails(user),
          csrf: Plug.CSRFProtection.get_csrf_token()
        })

      {:error, :invalid_link} ->
        invalid(conn)
    end
  end

  def sign_in(conn, %{"token" => token}),
    do: SignInController.sign_in_then(conn, "/invite/" <> URI.encode_www_form(token))

  def accept(conn, %{"token" => token}) do
    with user when user != nil <- SignInController.current_user(conn) || :signed_out,
         {:ok, {org, principal}} <- Invitations.accept_link(user, token) do
      Pages.render(conn, :invite_accepted, "Joined", %{
        org: org,
        server: URLs.base(conn),
        slack:
          Repo.with_org(org.id, fn -> Slack.connections(Bree.Scope.new(org, principal)) end)
          |> Enum.filter(&(&1.status == "active"))
      })
    else
      :signed_out ->
        redirect(conn, to: "/invite/" <> URI.encode_www_form(token))

      {:error, :invalid_link} ->
        invalid(conn)

      {:error, {:wrong_email, email}} ->
        message(
          conn,
          "Wrong account",
          "This invitation is for #{email}, which isn't one of your verified emails.",
          403
        )
    end
  end

  defp invalid(conn),
    do:
      message(
        conn,
        "This link doesn't work",
        "It was used, replaced by a newer link, withdrawn or expired. Ask whoever invited you for a new one.",
        404
      )

  defp message(conn, heading, body, status),
    do:
      Pages.render(conn, :message, heading, %{heading: heading, tone: :error, body: body}, status)
end
