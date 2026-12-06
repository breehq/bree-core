defmodule Bree.ReplicationTest do
  use Bree.DataCase, async: true

  import ExUnit.CaptureLog
  alias Bree.Repo.Replication

  test "a server with no replica has no failover to lose anything in" do
    assert Replication.finding(0, "", "on") == nil
  end

  test "replicas that commits don't wait for are an error" do
    assert Replication.finding(2, "", "on") =~ "none is synchronous"
    assert Replication.finding(1, "ANY 1 (a, b)", "local") =~ "synchronous_commit is local"
    assert Replication.finding(1, "ANY 1 (a, b)", "off") =~ "synchronous_commit is off"
  end

  test "a synchronous replica is none" do
    assert Replication.finding(2, "ANY 1 (a, b)", "on") == nil
    assert Replication.finding(1, "FIRST 1 (a)", "remote_apply") == nil
  end

  test "the check reads the server it's given, and says nothing of one without replicas" do
    assert capture_log(fn -> assert Replication.check() == :ok end) == ""
  end
end
