defmodule BreeWeb.Api.ToolPolicyController do
  @moduledoc """
  The organization's tool-call policy (ADR 0018): its switch, its MCP
  servers' switches and its rules. Members read and check; owners change it.
  """
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.Tools.Policy
  alias BreeWeb.Api.Errors

  plug :require_scope, "setup" when action in [:update, :update_server, :add_rule, :remove_rule]

  def action(conn, opts),
    do: Bree.Repo.with_org(conn.assigns.scope.org.id, fn -> super(conn, opts) end)

  def show(conn, _params), do: json(conn, %{policy: Policy.view(conn.assigns.scope.org.id)})

  def update(conn, params) do
    case Policy.put_settings(conn.assigns.scope, Map.take(params, ["mode", "allowed"])) do
      {:ok, _} -> show(conn, %{})
      {:error, reason} -> error(conn, reason)
    end
  end

  def update_server(conn, %{"name" => name} = params) do
    case Policy.put_server(conn.assigns.scope, name, Map.take(params, ["mode", "allowed"])) do
      {:ok, _} -> show(conn, %{})
      {:error, reason} -> error(conn, reason)
    end
  end

  @rule_fields ~w(tool outcome kinds repositories environments roles surfaces extension approvers timeout_seconds)

  def add_rule(conn, params) do
    case Policy.add_rule(conn.assigns.scope, Map.take(params, @rule_fields)) do
      {:ok, rule} -> conn |> put_status(201) |> json(%{rule: Policy.rule_view(rule)})
      {:error, reason} -> error(conn, reason)
    end
  end

  def remove_rule(conn, %{"id" => id}) do
    case Policy.remove_rule(conn.assigns.scope, id) do
      {:ok, rule} -> json(conn, %{rule: Policy.rule_view(rule), result: "removed"})
      {:error, reason} -> error(conn, reason)
    end
  end

  def check(conn, params) do
    attrs = Map.take(params, ~w(tool kind repository environment role extension surface))

    case Policy.explain(conn.assigns.scope, attrs) do
      {:ok, d} -> json(conn, %{decision: Policy.decision_view(d)})
      {:error, reason} -> error(conn, reason)
    end
  end

  defp error(conn, :not_an_owner),
    do:
      Errors.send_error(
        conn,
        403,
        "forbidden",
        "only an owner of this organization can change its tool policy"
      )

  defp error(conn, :not_found),
    do: Errors.send_error(conn, 404, "not_found", "no such rule or MCP server")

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
