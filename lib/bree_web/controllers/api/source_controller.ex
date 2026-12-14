defmodule BreeWeb.Api.SourceController do
  @moduledoc """
  Checks environment definitions (ADR 0016) with bree-builder's one parser, and
  their network requests against the organization's ceiling (ADR 0033), so
  authors find problems before they push.
  """
  use BreeWeb, :controller

  alias Bree.Builder
  alias BreeWeb.Api.Errors

  def validate(conn, %{"environments" => envs}) when is_map(envs) do
    case Builder.validate(envs) do
      {:ok, %{"environments" => results} = result} ->
        json(conn, %{
          result
          | "environments" => Bree.Network.with_ceiling(conn.assigns.scope.org.id, results)
        })

      {:ok, result} ->
        json(conn, result)

      {:error, e} ->
        builder_error(conn, e)
    end
  end

  def validate(conn, _),
    do: Errors.send_error(conn, 400, "invalid", "environments is required: {name: definition}")

  @doc false
  def builder_error(conn, %{status: status, error: code, message: message, body: body})
      when status in 400..499 do
    conn |> put_status(status) |> json(Map.merge(body, %{"error" => code, "message" => message}))
  end

  def builder_error(conn, %{message: message}),
    do: Errors.send_error(conn, 502, "builder_unavailable", message)
end
