defmodule BreeWeb.Api.TaskSettingsController do
  @moduledoc "When an organization's tasks end by themselves (ADR 0032)."
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.Tasks
  alias BreeWeb.Api.Errors

  @fields ["pull_request_closed_hours", "inactive_hours"]

  plug :require_scope, "write" when action in [:update]

  def show(conn, _params),
    do: json(conn, %{task_settings: view(Tasks.settings(conn.assigns.scope.org.id))})

  def update(conn, params) do
    case Tasks.put_settings(conn.assigns.scope, Map.take(params, @fields)) do
      {:ok, settings} ->
        json(conn, %{task_settings: view(settings)})

      {:error, :not_an_owner} ->
        Errors.send_error(
          conn,
          403,
          "forbidden",
          "only an owner of this organization can change task settings"
        )

      {:error, %Ecto.Changeset{}} ->
        Errors.send_error(
          conn,
          422,
          "invalid",
          "pull_request_closed_hours must be between 0 and #{Tasks.Settings.max_hours()}, " <>
            "and inactive_hours between 1 and #{Tasks.Settings.max_hours()}"
        )
    end
  end

  # The periods in effect, and which of them are the defaults.
  defp view(settings) do
    settings
    |> Tasks.Settings.effective()
    |> Map.put(:defaults, %{
      pull_request_closed_hours: is_nil(settings.pull_request_closed_hours),
      inactive_hours: is_nil(settings.inactive_hours)
    })
  end
end
