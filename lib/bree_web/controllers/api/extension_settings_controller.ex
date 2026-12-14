defmodule BreeWeb.Api.ExtensionSettingsController do
  @moduledoc "An organization's extension settings (ADR 0034): how long idle workflow instances are kept."
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.Extensions
  alias BreeWeb.Api.Errors

  @fields ["idle_expiry_days"]

  plug :require_scope, "write" when action in [:update]

  def show(conn, _params),
    do: json(conn, %{extension_settings: view(Extensions.settings(conn.assigns.scope.org.id))})

  def update(conn, params) do
    case Extensions.put_settings(conn.assigns.scope, Map.take(params, @fields)) do
      {:ok, settings} ->
        json(conn, %{extension_settings: view(settings)})

      {:error, :not_an_owner} ->
        Errors.send_error(
          conn,
          403,
          "forbidden",
          "only an owner of this organization can change extension settings"
        )

      {:error, %Ecto.Changeset{}} ->
        Errors.send_error(
          conn,
          422,
          "invalid",
          "idle_expiry_days must be between 1 and #{Extensions.Settings.max_days()}"
        )
    end
  end

  defp view(settings) do
    settings
    |> Extensions.Settings.effective()
    |> Map.put(:defaults, %{idle_expiry_days: is_nil(settings.idle_expiry_days)})
  end
end
