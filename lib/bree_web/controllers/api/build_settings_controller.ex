defmodule BreeWeb.Api.BuildSettingsController do
  @moduledoc "How an organization's builds run (ADR 0023)."
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.Builds
  alias BreeWeb.Api.Errors

  plug :require_scope, "write" when action in [:update]

  def show(conn, _params),
    do: json(conn, %{build_settings: view(Builds.settings(conn.assigns.scope.org.id))})

  def update(conn, params) do
    case Builds.put_settings(conn.assigns.scope, Map.take(params, ["executor_idle_minutes"])) do
      {:ok, settings} ->
        json(conn, %{build_settings: view(settings)})

      {:error, :not_an_owner} ->
        Errors.send_error(
          conn,
          403,
          "forbidden",
          "only an owner of this organization can change build settings"
        )

      {:error, %Ecto.Changeset{}} ->
        Errors.send_error(
          conn,
          422,
          "invalid",
          "executor_idle_minutes must be between 0 and 10080"
        )
    end
  end

  defp view(settings), do: %{executor_idle_minutes: settings.executor_idle_minutes}
end
