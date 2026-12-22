defmodule BreeWeb.Api.AppController do
  @moduledoc """
  Connected apps (ADR 0039): registering and changing them and turning them on
  or off for the organization (setup scope), and listing them.
  """
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.Apps
  alias BreeWeb.Api.Errors

  plug :require_scope,
       "setup" when action in [:create, :update, :put_access, :delete_access, :disable, :enable]

  def action(conn, opts),
    do: Bree.Repo.with_org(conn.assigns.scope.org.id, fn -> super(conn, opts) end)

  @fields ~w(jwks_url jwks mcp_url profiles link_email_domains)
  @lists ~w(tools tools_without_asking unattended_tools)

  def index(conn, _params) do
    scope = conn.assigns.scope
    json(conn, %{apps: Enum.map(Apps.list(scope), &Apps.view(scope, &1))})
  end

  def show(conn, %{"name" => name}),
    do: answer(conn, Apps.fetch(conn.assigns.scope, name))

  def create(conn, params) do
    attrs = Map.take(params, ["name", "instance"] ++ @fields ++ @lists)

    case Apps.register(conn.assigns.scope, attrs) do
      {:ok, app} -> conn |> put_status(201) |> answer({:ok, app})
      error -> answer(conn, error)
    end
  end

  def update(conn, %{"name" => name}) do
    attrs = Map.take(conn.body_params, @fields)
    answer(conn, Apps.update(conn.assigns.scope, name, attrs))
  end

  def put_access(conn, %{"name" => name} = params),
    do: answer(conn, Apps.put_access(conn.assigns.scope, name, Map.take(params, @lists)))

  def delete_access(conn, %{"name" => name}),
    do: answer(conn, Apps.remove_access(conn.assigns.scope, name), %{result: "removed"})

  def disable(conn, %{"name" => name}),
    do: answer(conn, Apps.disable(conn.assigns.scope, name))

  def enable(conn, %{"name" => name}),
    do: answer(conn, Apps.enable(conn.assigns.scope, name))

  defp answer(conn, result, extra \\ %{})

  defp answer(conn, {:ok, app}, extra),
    do: json(conn, Map.put(extra, :app, Apps.view(conn.assigns.scope, app)))

  defp answer(conn, {:error, reason}, _extra), do: error(conn, reason)

  defp error(conn, :not_an_owner),
    do:
      Errors.send_error(
        conn,
        403,
        "forbidden",
        "only an owner of this organization can change its apps"
      )

  defp error(conn, :not_instance_admin),
    do:
      Errors.send_error(
        conn,
        403,
        "forbidden",
        "only an admin of this Bree install can do this"
      )

  defp error(conn, :not_found),
    do: Errors.send_error(conn, 404, "not_found", "no app by that name")

  defp error(conn, {:invalid, message}), do: Errors.send_error(conn, 422, "invalid", message)
end
