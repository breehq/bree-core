defmodule BreeWeb.Api.ModelController do
  @moduledoc "The organization's model access (ADR 0012). Credentials go in; they never come back out."
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.Models
  alias BreeWeb.Api.{Errors, JSON}

  plug :require_scope, "setup" when action in [:put, :delete]

  def action(conn, opts),
    do: Bree.Repo.with_org(conn.assigns.scope.org.id, fn -> super(conn, opts) end)

  def index(conn, _params) do
    json(conn, %{models: Enum.map(Models.list(conn.assigns.scope), &JSON.render/1)})
  end

  def put(conn, %{"provider" => provider} = params) do
    case Models.set(conn.assigns.scope, provider, params["credential"]) do
      {:ok, secret} -> json(conn, %{model: JSON.render(secret), result: "set"})
      {:error, reason} -> error(conn, reason, provider)
    end
  end

  def delete(conn, %{"provider" => provider}) do
    case Models.remove(conn.assigns.scope, provider) do
      {:ok, secret} -> json(conn, %{model: JSON.render(secret), result: "deleted"})
      {:error, reason} -> error(conn, reason, provider)
    end
  end

  defp error(conn, :not_an_owner, _),
    do:
      Errors.send_error(
        conn,
        403,
        "forbidden",
        "only an owner of this organization can manage model access"
      )

  defp error(conn, :unknown_provider, p),
    do:
      Errors.send_error(
        conn,
        404,
        "not_found",
        "unknown provider #{p}; choose from: #{Enum.join(Models.providers(), ", ")}"
      )

  defp error(conn, :unrecognized_credential, p),
    do: Errors.send_error(conn, 422, "invalid", "that doesn't look like a #{p} API key or token")

  defp error(conn, :empty, _),
    do: Errors.send_error(conn, 422, "invalid", "the credential is empty")

  defp error(conn, :not_found, p),
    do: Errors.send_error(conn, 404, "not_found", "no #{p} credential is set")
end
