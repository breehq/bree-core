defmodule BreeWeb.Api.ProfileController do
  @moduledoc """
  Agent profiles (ADR 0040): publishing, activating and withdrawing versions, an
  organization's additions, and its default and Slack channels' profiles
  (setup scope), and reading them. `app` names a connected app's profile.
  """
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.Profiles
  alias BreeWeb.Api.Errors

  plug :require_scope,
       "setup"
       when action in [
              :publish,
              :activate,
              :withdraw,
              :start_trial,
              :trial,
              :put_addition,
              :put_default,
              :put_channel
            ]

  def action(conn, opts),
    do: Bree.Repo.with_org(conn.assigns.scope.org.id, fn -> super(conn, opts) end)

  @fields ~w(display_name instructions procedures tools model delegates harness)

  def index(conn, _params) do
    scope = conn.assigns.scope
    json(conn, %{profiles: Profiles.list(scope), default: Profiles.default(scope)})
  end

  def show(conn, %{"name" => name} = params) do
    case Profiles.show(conn.assigns.scope, name, params["app"]) do
      {:ok, profile} -> json(conn, %{profile: profile})
      error -> error(conn, error)
    end
  end

  def publish(conn, %{"name" => name} = params) do
    attrs = Map.take(conn.body_params, @fields)

    case Profiles.publish(conn.assigns.scope, name, params["app"], attrs) do
      {:ok, version} ->
        conn |> put_status(201) |> json(%{version: Profiles.version_view(version)})

      error ->
        error(conn, error)
    end
  end

  def activate(conn, %{"name" => name, "number" => number} = params) do
    with {:ok, move_open} <- flag(params["move_open"]),
         {:ok, version} <-
           Profiles.activate(conn.assigns.scope, name, params["app"], number,
             move_open: move_open
           ) do
      json(conn, %{version: Profiles.version_view(version)})
    else
      error -> error(conn, error)
    end
  end

  def withdraw(conn, %{"name" => name, "number" => number} = params) do
    case Profiles.withdraw(conn.assigns.scope, name, params["app"], number,
           activate: params["activate"]
         ) do
      {:ok, version} -> json(conn, %{version: Profiles.version_view(version)})
      error -> error(conn, error)
    end
  end

  def start_trial(conn, %{"name" => name} = params) do
    case Profiles.Trials.start(conn.assigns.scope, name, params["app"], conn.body_params) do
      {:ok, trial} -> conn |> put_status(201) |> json(%{trial: trial})
      error -> error(conn, error)
    end
  end

  def trial(conn, %{"name" => name, "id" => id} = params) do
    case Profiles.Trials.get(conn.assigns.scope, name, params["app"], id) do
      {:ok, trial} -> json(conn, %{trial: trial})
      error -> error(conn, error)
    end
  end

  defp flag(value) when value in [nil, false, "false"], do: {:ok, false}
  defp flag(value) when value in [true, "true"], do: {:ok, true}
  defp flag(_), do: {:error, {:invalid, "move_open is true or false"}}

  def put_addition(conn, %{"name" => name} = params) do
    case Profiles.put_addition(conn.assigns.scope, name, params["app"], params["text"]) do
      {:ok, text} -> json(conn, %{addition: text})
      error -> error(conn, error)
    end
  end

  def put_default(conn, params) do
    case Profiles.put_default(conn.assigns.scope, params["name"]) do
      {:ok, name} -> json(conn, %{default: name})
      error -> error(conn, error)
    end
  end

  def put_channel(conn, %{"id" => channel} = params) do
    case Profiles.put_channel(conn.assigns.scope, channel, params["name"]) do
      {:ok, name} -> json(conn, %{channel: channel, profile: name})
      error -> error(conn, error)
    end
  end

  defp error(conn, {:error, :not_an_owner}),
    do:
      Errors.send_error(
        conn,
        403,
        "forbidden",
        "only an owner of this organization can change its profiles"
      )

  defp error(conn, {:error, :not_instance_admin}),
    do:
      Errors.send_error(conn, 403, "forbidden", "only an admin of this Bree install can do this")

  defp error(conn, {:error, :not_found}),
    do: Errors.send_error(conn, 404, "not_found", "no profile or app by that name")

  defp error(conn, {:error, :no_version}),
    do: Errors.send_error(conn, 404, "not_found", "the profile has no version by that number")

  defp error(conn, {:error, :no_trial}),
    do: Errors.send_error(conn, 404, "not_found", "the profile has no trial by that id")

  defp error(conn, {:error, {:invalid, message}}),
    do: Errors.send_error(conn, 422, "invalid", message)
end
