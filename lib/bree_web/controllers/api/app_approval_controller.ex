defmodule BreeWeb.Api.AppApprovalController do
  @moduledoc """
  The approvals an app's access token reaches (ADR 0039): those for its own
  person in its own conversation, decided through the same functions as
  everyone else's.
  """
  use BreeWeb, :controller

  alias Bree.{Approvals, Scope}
  alias BreeWeb.Api.Errors

  def action(conn, opts),
    do: Bree.Repo.with_org(conn.assigns.app_auth.org.id, fn -> super(conn, opts) end)

  def index(conn, params) do
    %{org: org, token: token, principal: principal} = conn.assigns.app_auth

    approvals =
      Approvals.list_for_app(
        org.id,
        token.conversation_id,
        principal.id,
        Map.take(params, ["status"])
      )

    json(conn, %{approvals: Enum.map(approvals, &Approvals.view_for_app(&1, principal))})
  end

  def approve(conn, %{"id" => id} = params), do: decide(conn, id, {:approve, params["option"]})
  def decline(conn, %{"id" => id}), do: decide(conn, id, :decline)

  defp decide(conn, id, decision) do
    %{org: org, token: token, principal: principal} = conn.assigns.app_auth

    with {:ok, _} <- Approvals.get_for_app(org.id, token.conversation_id, principal.id, id),
         {:ok, a} <-
           Approvals.decide(Scope.new(org, principal), id, decision, token.conversation_id) do
      json(conn, %{approval: Approvals.view_for_app(a, principal)})
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  defp error(conn, :not_found), do: Errors.send_error(conn, 404, "not_found", "no such approval")

  defp error(conn, {:not_pending, status}),
    do: Errors.send_error(conn, 409, "not_pending", "it's already #{status}")

  defp error(conn, :forbidden),
    do: Errors.send_error(conn, 403, "forbidden", "only a person can decide this")

  defp error(conn, {:forbidden, why}), do: Errors.send_error(conn, 403, "forbidden", why)
  defp error(conn, {:invalid, message}), do: Errors.send_error(conn, 422, "invalid", message)
end
