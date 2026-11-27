defmodule BreeWeb.Api.BuildController do
  @moduledoc """
  Environment builds (ADR 0016). Owners start them; with `follow`, the
  response streams the build's events as NDJSON until it's ready or failed,
  then the build itself.
  """
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.{Builds, Environments}
  alias BreeWeb.Api.{Errors, JSON}

  plug :require_scope, "write" when action in [:create]

  @follow_ms 45 * 60_000

  def create(conn, %{"name" => name} = params) do
    follow = params["follow"] in [true, "true"]

    started =
      case params do
        %{"repository" => repo} when is_binary(repo) ->
          Builds.start_from_repository(conn.assigns.scope, name, repo, params["ref"],
            follow: follow
          )

        _ ->
          Builds.start(conn.assigns.scope, name, params["tree"], follow: follow)
      end

    case started do
      {:ok, build} when follow ->
        stream(conn, build)

      {:ok, build} ->
        conn |> put_status(202) |> json(%{build: JSON.render(build)})

      {:error, :invalid_tree} ->
        Errors.send_error(
          conn,
          400,
          "invalid",
          "tree must be a tree digest from POST /sources/trees"
        )

      {:error, :not_found} ->
        Errors.send_error(
          conn,
          404,
          "not_found",
          "no environment named #{name}; an owner can add one: bree environments create #{name}"
        )

      {:error, :not_an_owner} ->
        Errors.send_error(
          conn,
          403,
          "forbidden",
          "only an owner of this organization can build environments"
        )

      {:error, reason} ->
        BreeWeb.Api.GitController.send_git_error(conn, reason)
    end
  end

  def index(conn, %{"name" => name}) do
    org_id = conn.assigns.scope.org.id

    case Environments.get(org_id, name) do
      nil -> Errors.send_error(conn, 404, "not_found", "no environment named #{name}")
      env -> json(conn, %{builds: Enum.map(Builds.list(org_id, env), &JSON.render/1)})
    end
  end

  def show(conn, %{"id" => id}) do
    case Builds.get(conn.assigns.scope.org.id, id) do
      nil -> Errors.send_error(conn, 404, "not_found", "no build #{id}")
      build -> json(conn, %{build: JSON.render(build)})
    end
  end

  defp stream(conn, build) do
    conn =
      conn
      |> put_resp_content_type("application/x-ndjson")
      |> send_chunked(200)

    {:ok, conn} = chunk(conn, line(%{event: "started", build: JSON.render(build)}))
    loop(conn, build, System.monotonic_time(:millisecond) + @follow_ms)
  end

  defp loop(conn, build, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:build_event, id, event} when id == build.id ->
        case chunk(conn, line(event)) do
          {:ok, conn} ->
            if event[:event] in ["ready", "failed"],
              do: finish(conn, build),
              else: loop(conn, build, deadline)

          {:error, _closed} ->
            conn
        end
    after
      remaining -> conn
    end
  end

  defp finish(conn, build) do
    build = Builds.get(build.org_id, build.id)
    {_, conn} = chunk(conn, line(%{event: "build", build: JSON.render(build)}))
    conn
  end

  defp line(map), do: Jason.encode!(map) <> "\n"
end
