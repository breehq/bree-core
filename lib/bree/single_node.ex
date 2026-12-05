defmodule Bree.SingleNode do
  @moduledoc """
  Holds an install-wide Postgres advisory lock, without which a node starts
  no coordinators, sweepers or listeners. The core is safe on one node only
  until coordinators have owners and fencing (docs/architecture.md), so a
  second node waits here, logging an error, and serves nothing.

  The lock lives as long as one dedicated connection. That connection stops
  on any disconnect instead of reconnecting, which takes this process and
  everything started after it down with it.
  """
  use GenServer
  require Logger

  @lock "bree.core.single_node"
  @retry_ms 5_000
  @check_ms 5_000

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Opens a connection that stops, rather than reconnects, when it's lost."
  def connect do
    Bree.Repo.Postgres.config()
    |> Keyword.take(
      ~w(hostname port socket_dir username password database ssl ssl_opts parameters)a
    )
    |> Keyword.merge(backoff_type: :stop, pool_size: 1, socket_options: [keepalive: true])
    |> Postgrex.start_link()
  end

  @doc "Takes the named lock for the connection's session, if no other session holds it."
  def try_lock(conn, name \\ @lock) do
    %{rows: [[held]]} =
      Postgrex.query!(conn, "SELECT pg_try_advisory_lock(hashtext($1))", [name])

    held
  end

  @impl true
  def init(_opts) do
    {:ok, conn} = connect()
    wait(conn)
    Process.send_after(self(), :check, @check_ms)
    {:ok, conn}
  end

  @impl true
  def handle_info(:check, conn) do
    Postgrex.query!(conn, "SELECT 1", [], timeout: @check_ms)
    Process.send_after(self(), :check, @check_ms)
    {:noreply, conn}
  end

  defp wait(conn) do
    if try_lock(conn) do
      Logger.info("this node holds the single-node lock")
    else
      Logger.error(
        "another core node holds the single-node lock for this database; " <>
          "this node starts nothing until it's released, because the core runs on one node only"
      )

      Process.sleep(@retry_ms)
      wait(conn)
    end
  end
end
