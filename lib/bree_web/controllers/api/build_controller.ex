defmodule BreeWeb.Api.BuildController do
  @moduledoc """
  Environment builds (ADRs 0016, 0019). Tasks build what they need on their
  own; owners can build an environment of a repository ahead of time, or to
  see why it fails. With `follow`, the response streams the build's events as
  NDJSON until it's ready or failed, then the build itself.
  """
  use BreeWeb, :controller

  import BreeWeb.Api.Auth
  alias Bree.Builds
  alias BreeWeb.Api.{Errors, JSON}

  plug :require_scope, "write" when action in [:create, :delete]
  plug :require_scope, "setup" when action in [:approve, :revoke]

  @follow_ms 45 * 60_000

  def create(conn, %{"repository" => path} = params) when is_binary(path) do
    follow = params["follow"] in [true, "true"]

    rerun =
      case params["rerun"] do
        list when is_list(list) -> Enum.filter(list, &is_binary/1)
        s when is_binary(s) and s != "" -> String.split(s, ",", trim: true)
        _ -> []
      end

    case Builds.start(conn.assigns.scope, path, params["ref"], params["environment"],
           follow: follow,
           no_cache: params["no_cache"] in [true, "true"],
           rerun: rerun
         ) do
      {:ok, build} when follow ->
        stream(conn, build)

      {:ok, build} ->
        conn |> put_status(202) |> json(%{build: JSON.render(build)})

      {:error, :no_environments} ->
        Errors.send_error(
          conn,
          422,
          "no_environments",
          "#{path} defines no environments in .bree/environments/; its tasks use the generic one"
        )

      {:error, :not_an_owner} ->
        Errors.send_error(
          conn,
          403,
          "forbidden",
          "only an owner of this organization can build environments"
        )

      {:error, message} when is_binary(message) ->
        Errors.send_error(conn, 422, "invalid", message)

      {:error, reason} ->
        BreeWeb.Api.GitController.send_git_error(conn, reason)
    end
  end

  def create(conn, _params),
    do: Errors.send_error(conn, 400, "invalid", "repository is required: owner/name")

  @doc "Approves secrets for a build's environment and builds it again (ADR 0025)."
  def approve(conn, %{"id" => id} = params) do
    names = Enum.filter(List.wrap(params["secrets"]), &is_binary/1)

    case Builds.approve(conn.assigns.scope, id, names) do
      {:ok, build} ->
        conn |> put_status(202) |> json(%{build: JSON.render(build)})

      {:error, :not_an_owner} ->
        Errors.send_error(
          conn,
          403,
          "forbidden",
          "only an owner of this organization can approve secrets for a build"
        )

      {:error, :not_found} ->
        Errors.send_error(conn, 404, "not_found", "no build #{id}")

      {:error, :not_finished} ->
        Errors.send_error(
          conn,
          409,
          "running",
          "the build is still running; approve it once it has finished"
        )

      {:error, :no_secrets} ->
        Errors.send_error(conn, 400, "invalid", "name the secrets to approve")

      {:error, {:unknown_secret, name}} ->
        Errors.send_error(conn, 404, "not_found", "no secret #{name}")
    end
  end

  @doc "The secrets owners approved for environments (ADR 0025)."
  def approvals(conn, _params),
    do: json(conn, %{approvals: Builds.approvals(conn.assigns.scope)})

  def revoke(conn, %{"id" => id}) do
    case Builds.revoke(conn.assigns.scope, id) do
      {:ok, approval} ->
        json(conn, %{revoked: approval})

      {:error, :not_an_owner} ->
        Errors.send_error(conn, 403, "forbidden", "only an owner can revoke an approval")

      {:error, :not_found} ->
        Errors.send_error(conn, 404, "not_found", "no approval #{id}")
    end
  end

  def index(conn, %{"repository" => path}) when is_binary(path) do
    org_id = conn.assigns.scope.org.id

    case Bree.Git.get_repository(org_id, path) do
      {:ok, repo} -> json(conn, %{builds: Enum.map(Builds.list(org_id, repo), &JSON.render/1)})
      {:error, reason} -> BreeWeb.Api.GitController.send_git_error(conn, reason)
    end
  end

  def index(conn, _params),
    do: Errors.send_error(conn, 400, "invalid", "repository is required: owner/name")

  def show(conn, %{"id" => id}) do
    case Builds.get(conn.assigns.scope.org.id, id) do
      nil -> Errors.send_error(conn, 404, "not_found", "no build #{id}")
      build -> json(conn, %{build: JSON.render(build)})
    end
  end

  @doc "Follows a build's events until it's ready or failed, then sends the build."
  def events(conn, %{"id" => id}) do
    org_id = conn.assigns.scope.org.id
    # Subscribed before reading, so no event falls between the two.
    Builds.subscribe(id)

    case Builds.get(org_id, id) do
      nil ->
        Errors.send_error(conn, 404, "not_found", "no build #{id}")

      %{status: status} = build when status in ["ready", "failed"] ->
        conn
        |> put_resp_content_type("application/x-ndjson")
        |> send_chunked(200)
        |> finish(build)

      build ->
        stream(conn, build)
    end
  end

  def delete(conn, %{"id" => id}) do
    case Builds.cancel(conn.assigns.scope, id) do
      {:ok, build} ->
        json(conn, %{build: JSON.render(build)})

      {:error, :not_found} ->
        Errors.send_error(conn, 404, "not_found", "no build #{id}")

      {:error, :forbidden} ->
        Errors.send_error(
          conn,
          403,
          "forbidden",
          "only an owner, or whoever started it, can cancel a build"
        )

      {:error, :not_running} ->
        Errors.send_error(conn, 409, "not_running", "build #{id} isn't running")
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
      min(remaining, Bree.recheck_ms()) ->
        cond do
          Builds.get(build.org_id, build.id).status in ["ready", "failed"] -> finish(conn, build)
          remaining == 0 or Bree.Instance.draining?() -> conn
          true -> loop(conn, build, deadline)
        end
    end
  end

  defp finish(conn, build) do
    build = Builds.get(build.org_id, build.id)
    {_, conn} = chunk(conn, line(%{event: "build", build: JSON.render(build)}))
    conn
  end

  defp line(map), do: Jason.encode!(map) <> "\n"
end
