defmodule BreeWeb.Api.ToolCacheController do
  @moduledoc """
  The organization's tool caches (ADR 0023): incremental caches steps start
  from when they rerun. Owners can evict one, so builds start it afresh.
  """
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.Builds
  alias BreeWeb.Api.Errors

  plug :require_scope, "write" when action in [:delete]

  def index(conn, _params) do
    case Builds.tool_caches(conn.assigns.scope) do
      {:ok, caches} -> json(conn, %{tool_caches: caches})
      {:error, e} -> Errors.send_error(conn, 502, "builder", e.message)
    end
  end

  def delete(conn, %{"name" => name}) do
    case Builds.evict_tool_cache(conn.assigns.scope, name) do
      :ok ->
        send_resp(conn, 204, "")

      {:error, :not_an_owner} ->
        Errors.send_error(
          conn,
          403,
          "forbidden",
          "only an owner of this organization can evict tool caches"
        )

      {:error, e} ->
        Errors.send_error(conn, 502, "builder", e.message)
    end
  end
end
