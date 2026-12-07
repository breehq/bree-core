defmodule BreeWeb.Api.InvitationController do
  @moduledoc "Inviting people into an organization. Owners only."
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  require Logger
  alias Bree.{Audit, Invitations, Slack}
  alias BreeWeb.Api.{Errors, JSON}
  alias BreeWeb.URLs

  plug :require_scope, "setup" when action in [:create, :delete]

  def action(conn, opts),
    do: Bree.Repo.with_org(conn.assigns.scope.org.id, fn -> super(conn, opts) end)

  def index(conn, _params) do
    json(conn, %{invitations: Enum.map(Invitations.list(conn.assigns.scope), &JSON.render/1)})
  end

  # `slack`: also send the link to this person in the organization's Slack workspace,
  # as @name or a member id. The invitation stands whether or not that succeeds.
  def create(conn, params) do
    scope = conn.assigns.scope

    case Invitations.create(scope, Map.take(params, ["email", "role"])) do
      {:ok, invitation, result, token} ->
        url = URLs.base(conn) <> "/invite/" <> token

        conn
        |> put_status(if result == :created, do: 201, else: 200)
        |> json(%{
          invitation: JSON.render(invitation),
          result: result,
          url: url,
          slack: slack(scope, params["slack"], invitation, url)
        })

      {:error, :not_an_owner} ->
        not_owner(conn)

      {:error, :already_member} ->
        Errors.send_error(conn, 409, "conflict", "#{params["email"]} is already a member")

      {:error, %Ecto.Changeset{} = cs} ->
        conn
        |> put_status(422)
        |> json(%{error: "invalid", message: "invalid invitation", errors: JSON.errors(cs)})
    end
  end

  def delete(conn, %{"id" => id}) do
    case Invitations.revoke(conn.assigns.scope, id) do
      {:ok, inv} ->
        json(conn, %{invitation: JSON.render(inv), result: "revoked"})

      {:error, :not_an_owner} ->
        not_owner(conn)

      {:error, :not_found} ->
        Errors.send_error(conn, 404, "not_found", "no pending invitation #{id}")
    end
  end

  defp slack(_scope, who, _invitation, _url) when who in [nil, ""], do: nil

  defp slack(scope, who, invitation, url) do
    text =
      "#{scope.principal.name} invited you to #{scope.org.name} on Bree. " <>
        "<#{url}|Join #{scope.org.name}>: it signs you in with GitHub, as #{invitation.email}. " <>
        "The link works once, until #{Calendar.strftime(invitation.expires_at, "%B %-d")}."

    case Slack.direct_message(scope, who, text) do
      {:ok, %{user: user}} ->
        Audit.record!(scope.org.id, "invitation.sent",
          principal_id: scope.principal.id,
          subject: invitation,
          data: %{via: "slack", slack_user: user}
        )

        %{status: "sent", user: user}

      {:error, message} ->
        Logger.warning("sending invitation #{invitation.id} in Slack failed: #{message}")
        %{status: "failed", error: message}
    end
  end

  defp not_owner(conn),
    do:
      Errors.send_error(
        conn,
        403,
        "forbidden",
        "only an owner of this organization can manage invitations"
      )
end
