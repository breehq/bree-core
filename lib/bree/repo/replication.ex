defmodule Bree.Repo.Replication do
  @moduledoc """
  Whether a failover of Postgres can lose what it acknowledged (ADR 0028). A
  server that streams to replicas, none of them synchronously, can: a grant
  removed or a message accepted may be gone after one. `check/0` says so in
  the log, at every start, where the server lets the core's role see it.
  """
  require Logger
  alias Bree.Repo.Postgres, as: Pg

  @doc "Logs an error when the server has replicas and none is synchronous."
  def check do
    %{rows: [[replicas, standbys, commit]]} =
      Pg.query!(
        """
        SELECT (SELECT count(*) FROM pg_stat_replication),
               current_setting('synchronous_standby_names'),
               current_setting('synchronous_commit')
        """,
        [],
        log: false
      )

    if finding = finding(replicas, standbys, commit) do
      Logger.error(
        "Postgres has #{replicas} replica(s), and #{finding}. If the database fails over to one of them, changes people were told were made can be lost: see docs/deploying.md"
      )
    end

    :ok
  rescue
    e -> Logger.warning("couldn't tell how Postgres is replicated: #{Exception.message(e)}")
  end

  @doc "Why a commit isn't on a replica when it's acknowledged, or nil when it is, or there's no replica."
  def finding(0, _standbys, _commit), do: nil

  def finding(_replicas, "", _commit),
    do: "none is synchronous (synchronous_standby_names is empty)"

  def finding(_replicas, _standbys, commit) when commit in ["off", "local"],
    do: "commits don't wait for one (synchronous_commit is #{commit})"

  def finding(_replicas, _standbys, _commit), do: nil
end
