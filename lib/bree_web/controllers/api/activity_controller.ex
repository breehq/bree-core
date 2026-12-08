defmodule BreeWeb.Api.ActivityController do
  @moduledoc """
  Streams an organization's activity as NDJSON, for its owners: a `snapshot`
  line first, then an `event` line for each thing that happens, until `wait`
  seconds pass (at most 600) or the node drains. Clients reconnect for a fresh
  snapshot.
  """
  use BreeWeb, :controller

  alias Bree.Activity
  alias BreeWeb.Api.Errors

  @max_wait 600
  @ping_ms 15_000

  def show(conn, params) do
    %{org: org, principal: principal} = conn.assigns.scope

    if principal.role == "owner" do
      Activity.subscribe(org.id)
      wait = min(int(params["wait"], @max_wait), @max_wait)
      deadline = System.monotonic_time(:millisecond) + wait * 1000

      conn =
        conn
        |> put_resp_content_type("application/x-ndjson")
        |> put_resp_header("cache-control", "no-cache")
        |> put_resp_header("x-accel-buffering", "no")
        |> send_chunked(200)

      case send_line(conn, %{type: "snapshot", snapshot: Activity.snapshot(org)}) do
        {:ok, conn} -> loop(conn, deadline)
        {:error, _} -> conn
      end
    else
      Errors.send_error(
        conn,
        403,
        "forbidden",
        "only an owner can follow the organization's activity"
      )
    end
  end

  defp loop(conn, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 or Bree.Instance.draining?() do
      conn
    else
      line =
        receive do
          {:activity, event} -> %{type: "event", event: event}
        after
          min(remaining, @ping_ms) -> %{type: "ping"}
        end

      case send_line(conn, line) do
        {:ok, conn} -> loop(conn, deadline)
        {:error, _closed} -> conn
      end
    end
  end

  defp send_line(conn, line), do: chunk(conn, Jason.encode!(line) <> "\n")

  defp int(nil, default), do: default

  defp int(v, default) do
    case Integer.parse(to_string(v)) do
      {n, ""} when n > 0 -> n
      _ -> default
    end
  end
end
