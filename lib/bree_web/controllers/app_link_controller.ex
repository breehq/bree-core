defmodule BreeWeb.AppLinkController do
  @moduledoc """
  An app's account link (ADR 0039): it shows the identity to be joined, sends
  its holder to sign in, and joins it only on their confirmation.
  """
  use BreeWeb, :controller

  alias Bree.Apps.Links
  alias Bree.People.User
  alias BreeWeb.{Pages, SignInController}

  def show(conn, %{"token" => token}) do
    case Links.pending(token) do
      {:ok, %{app: app, org: org, identity: identity}} ->
        Pages.render(conn, :app_link, "Link your account", %{
          app: app,
          org: org,
          identity: identity,
          token: token,
          user: SignInController.current_user(conn)
        })

      {:error, :invalid_link} ->
        invalid(conn)
    end
  end

  def sign_in(conn, %{"token" => token}),
    do: SignInController.sign_in_then(conn, "/app-link/" <> URI.encode_www_form(token))

  def confirm(conn, %{"token" => token}) do
    with %User{} = user <- SignInController.current_user(conn) || :signed_out,
         {:ok, %{app: app}} <- Links.confirm(token, user) do
      Pages.render(conn, :message, "Linked", %{
        heading: "Linked your account in #{app.name}",
        tone: :ok,
        body: "Bree knows you there as #{user.name} now. You can close this page."
      })
    else
      :signed_out ->
        redirect(conn, to: "/app-link/" <> URI.encode_www_form(token))

      {:error, :invalid_link} ->
        invalid(conn)

      {:error, :other_account_linked} ->
        message(
          conn,
          "Already linked",
          "Your account is already linked to another person in this app.",
          409
        )

      {:error, :already_linked} ->
        message(conn, "Already linked", "This person in the app is already linked.", 409)
    end
  end

  defp invalid(conn),
    do:
      message(
        conn,
        "This link doesn't work",
        "It was used or has expired. Ask the app for a new one.",
        404
      )

  defp message(conn, heading, body, status),
    do:
      Pages.render(conn, :message, heading, %{heading: heading, tone: :error, body: body}, status)
end
