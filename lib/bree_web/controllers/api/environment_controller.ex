defmodule BreeWeb.Api.EnvironmentController do
  @moduledoc "The organization's environments (ADR 0014). Owners create and retry them."
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.Environments
  alias BreeWeb.Api.{Errors, JSON}

  plug :require_scope, "setup" when action in [:create, :retry]

  def action(conn, opts),
    do: Bree.Repo.with_org(conn.assigns.scope.org.id, fn -> super(conn, opts) end)

  def index(conn, _params) do
    json(conn, %{
      environments: Enum.map(Environments.list(conn.assigns.scope.org.id), &JSON.render/1)
    })
  end

  def show(conn, %{"name" => name}) do
    case Environments.get(conn.assigns.scope.org.id, name) do
      nil -> not_found(conn, name)
      env -> json(conn, %{environment: JSON.render(env)})
    end
  end

  def create(conn, params) do
    case Environments.create(conn.assigns.scope, params["name"]) do
      {:ok, env, result} ->
        conn
        |> put_status(if result == :created, do: 201, else: 200)
        |> json(%{environment: JSON.render(env), result: result})

      {:error, :not_an_owner} ->
        not_owner(conn)

      {:error, %Ecto.Changeset{} = cs} ->
        conn
        |> put_status(422)
        |> json(%{error: "invalid", message: "invalid environment", errors: JSON.errors(cs)})
    end
  end

  def retry(conn, %{"name" => name}) do
    case Environments.retry(conn.assigns.scope, name) do
      {:ok, env} -> json(conn, %{environment: JSON.render(env), result: "retrying"})
      {:error, :not_an_owner} -> not_owner(conn)
      {:error, :not_found} -> not_found(conn, name)
    end
  end

  defp not_found(conn, name),
    do: Errors.send_error(conn, 404, "not_found", "no environment named #{name}")

  defp not_owner(conn),
    do:
      Errors.send_error(
        conn,
        403,
        "forbidden",
        "only an owner of this organization can manage environments"
      )
end
