defmodule BreeWeb.Api.ApprovalController do
  @moduledoc """
  Approvals (ADR 0035): tool calls waiting for a person, agents' requests
  for network access, versions of extensions and activating a profile's
  version. People see those for them (owners see all) and decide those they
  may. Deciding needs a person's token with the write scope; what only owners
  decide (extension versions, profile versions, additions to the network
  baseline) needs the setup scope too.
  """
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.Approvals
  alias BreeWeb.Api.Errors

  plug :require_scope, "write" when action in [:approve, :decline]

  def action(conn, opts),
    do: Bree.Repo.with_org(conn.assigns.scope.org.id, fn -> super(conn, opts) end)

  def index(conn, params) do
    scope = conn.assigns.scope
    filters = Map.take(params, ~w(status kind task conversation agent))

    json(conn, %{
      approvals: Enum.map(Approvals.list(scope, filters), &Approvals.view(&1, scope.principal))
    })
  end

  def show(conn, %{"id" => id}) do
    case Approvals.get(conn.assigns.scope, id) do
      {:ok, a} -> json(conn, %{approval: Approvals.view(a, conn.assigns.scope.principal)})
      {:error, reason} -> error(conn, reason)
    end
  end

  def approve(conn, %{"id" => id} = params), do: decide(conn, id, {:approve, params["option"]})
  def decline(conn, %{"id" => id}), do: decide(conn, id, :decline)

  defp decide(conn, id, decision) do
    scope = conn.assigns.scope

    with {:ok, a} <- Approvals.get(scope, id),
         %Plug.Conn{halted: false} = conn <- owner_scope(conn, a, decision),
         {:ok, a} <- Approvals.decide(scope, id, decision) do
      json(conn, %{approval: Approvals.view(a, scope.principal)})
    else
      %Plug.Conn{halted: true} = conn -> conn
      {:error, reason} -> error(conn, reason)
    end
  end

  defp owner_scope(conn, %{kind: kind}, _)
       when kind in ["extension_version", "profile_activation"],
       do: require_scope(conn, "setup")

  defp owner_scope(conn, %{kind: "network_access"}, {:approve, "baseline"}),
    do: require_scope(conn, "setup")

  defp owner_scope(conn, _a, _decision), do: conn

  defp error(conn, :not_found), do: Errors.send_error(conn, 404, "not_found", "no such approval")

  defp error(conn, {:not_pending, status}),
    do: Errors.send_error(conn, 409, "not_pending", "it's already #{status}")

  defp error(conn, :forbidden),
    do: Errors.send_error(conn, 403, "forbidden", "only a person can decide this")

  defp error(conn, :not_an_owner),
    do: Errors.send_error(conn, 403, "forbidden", "only an owner can decide this")

  defp error(conn, {:forbidden, why}), do: Errors.send_error(conn, 403, "forbidden", why)
  defp error(conn, {:invalid, message}), do: Errors.send_error(conn, 422, "invalid", message)
end
