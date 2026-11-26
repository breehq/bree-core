defmodule BreeWeb.Api.OrgController do
  @moduledoc "The person's organizations, and creating one (instance admins only)."
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.Organizations
  alias BreeWeb.Api.{Errors, JSON}

  plug :require_scope, "setup" when action in [:create]

  def index(conn, _params) do
    json(conn, %{
      organizations:
        Enum.map(Organizations.memberships(conn.assigns.auth.user), &JSON.membership/1)
    })
  end

  def create(conn, params) do
    user = conn.assigns.auth.user

    case Organizations.create(user, Map.take(params, ["name", "slug"])) do
      {:ok, org, result} ->
        membership = {org, Organizations.membership(user, org)}

        conn
        |> put_status(if result == :created, do: 201, else: 200)
        |> json(%{organization: JSON.membership(membership), result: result})

      {:error, :not_instance_admin} ->
        Errors.send_error(
          conn,
          403,
          "forbidden",
          "only an admin of this install can create organizations"
        )

      {:error, :slug_taken} ->
        Errors.send_error(conn, 409, "conflict", "the slug \"#{params["slug"]}\" is taken")

      {:error, %Ecto.Changeset{} = cs} ->
        conn
        |> put_status(422)
        |> json(%{error: "invalid", message: "invalid organization", errors: JSON.errors(cs)})
    end
  end
end
