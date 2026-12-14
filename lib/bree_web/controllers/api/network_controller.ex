defmodule BreeWeb.Api.NetworkController do
  @moduledoc """
  The organization's network policy for agents' sandboxes (ADR 0033): its
  baseline rules, the presets they can name, the ceiling on environments'
  requests, and agents' requests for access. Members read; owners change.
  """
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.Network
  alias Bree.Network.Requests
  alias BreeWeb.Api.Errors

  plug :require_scope, "setup" when action in [:update, :add_rule, :remove_rule, :approve]
  plug :require_scope, "write" when action in [:decline]

  def action(conn, opts),
    do: Bree.Repo.with_org(conn.assigns.scope.org.id, fn -> super(conn, opts) end)

  def show(conn, _params), do: json(conn, %{network: Network.view(conn.assigns.scope.org.id)})

  def update(conn, params) do
    attrs = Map.take(params, ["ceiling", "member_ceiling", "requests", "open"])

    case Network.put_settings(conn.assigns.scope, attrs) do
      {:ok, _} -> show(conn, %{})
      {:error, reason} -> error(conn, reason)
    end
  end

  def add_rule(conn, params) do
    attrs =
      Map.take(params, ["preset", "hosts", "ports", "mode", "kinds", "repositories", "open"])

    case Network.add_rule(conn.assigns.scope, attrs) do
      {:ok, rule} -> conn |> put_status(201) |> json(%{rule: Network.rule_view(rule)})
      {:error, reason} -> error(conn, reason)
    end
  end

  def remove_rule(conn, %{"id" => id}) do
    case Network.remove_rule(conn.assigns.scope, id) do
      {:ok, rule} -> json(conn, %{rule: Network.rule_view(rule), result: "removed"})
      {:error, reason} -> error(conn, reason)
    end
  end

  def requests(conn, params) do
    requests = Requests.list(conn.assigns.scope, Map.take(params, ["status"]))
    json(conn, %{requests: Enum.map(requests, &Requests.view/1)})
  end

  def request(conn, %{"id" => id}) do
    case Requests.get(conn.assigns.scope, id) do
      {:ok, r} -> json(conn, %{request: Requests.view(r)})
      {:error, reason} -> error(conn, reason)
    end
  end

  def approve(conn, %{"id" => id} = params) do
    case Requests.approve(conn.assigns.scope, id, params["scope"] || "task") do
      {:ok, r} -> json(conn, %{request: Requests.view(r)})
      {:error, reason} -> error(conn, reason)
    end
  end

  def decline(conn, %{"id" => id}) do
    case Requests.decline(conn.assigns.scope, id) do
      {:ok, r} -> json(conn, %{request: Requests.view(r)})
      {:error, reason} -> error(conn, reason)
    end
  end

  defp error(conn, :not_an_owner),
    do:
      Errors.send_error(
        conn,
        403,
        "forbidden",
        "only an owner of this organization can change its network policy"
      )

  defp error(conn, :forbidden),
    do: Errors.send_error(conn, 403, "forbidden", "only a person can decide this")

  defp error(conn, {:forbidden, why}), do: Errors.send_error(conn, 403, "forbidden", why)

  defp error(conn, :not_found),
    do: Errors.send_error(conn, 404, "not_found", "no such rule or request")

  defp error(conn, {:not_pending, status}),
    do: Errors.send_error(conn, 409, "not_pending", "the request is already #{status}")

  defp error(conn, {:unknown_repository, path}),
    do:
      Errors.send_error(
        conn,
        422,
        "invalid",
        "#{inspect(path)} isn't a repository connected to this organization"
      )

  defp error(conn, {:invalid, message}), do: Errors.send_error(conn, 422, "invalid", message)
end
