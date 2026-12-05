defmodule Bree.ClaimsTest do
  use Bree.DataCase, async: false

  alias Bree.{Claims, Instance}
  alias Bree.Claims.{Claim, Lost}

  setup do
    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Claims", slug: "claims", atespace: "claims"})

    Repo.put_org(org.id)
    %{org: org}
  end

  # Another core node's incarnation, whose last heartbeat was `age_s` ago.
  defp instance(age_s) do
    id = Ecto.UUID.generate()

    Bree.Repo.Postgres.query!(
      """
      INSERT INTO core_instances (id, node, version, started_at, heartbeat_at)
      VALUES ($1, 'other@host', '0', now(), now() - make_interval(secs => $2))
      """,
      [Ecto.UUID.dump!(id), age_s]
    )

    id
  end

  # The node this instance last said it is: a test that starts distribution renames it.
  defp recorded_node do
    %{rows: [[name]]} =
      Bree.Repo.Postgres.query!("SELECT node FROM core_instances WHERE id = $1", [
        Ecto.UUID.dump!(Instance.id())
      ])

    String.to_atom(name)
  end

  defp give(%Claim{kind: kind, key: key}, instance_id) do
    Repo.query!(
      """
      UPDATE coordinator_claims SET instance_id = $3, epoch = nextval('coordinator_epochs')
      WHERE kind = $1 AND key = $2
      """,
      [kind, key, Ecto.UUID.dump!(instance_id)]
    )
  end

  test "a claim is one instance's at a time, and each acquisition has a higher epoch", %{org: org} do
    assert {:ok, %Claim{epoch: first} = claim} = Claims.acquire("agent", "a1", org.id)
    assert claim.instance_id == Instance.id()
    assert {:ok, %Claim{epoch: again}} = Claims.acquire("agent", "a1", org.id)
    assert again > first
    assert Claims.owner_node("agent", "a1") == recorded_node()

    give(claim, instance(1))
    assert :taken = Claims.acquire("agent", "a1", org.id)
    assert Claims.owner_node("agent", "a1") == :other@host

    # Its owner's heartbeat lapses: the claim is anyone's.
    give(claim, instance(60))
    assert Claims.owner_node("agent", "a1") == nil
    assert {:ok, %Claim{epoch: taken} = mine} = Claims.acquire("agent", "a1", org.id)
    assert taken > again

    :ok = Claims.release(mine)
    assert %Claim{instance_id: nil, epoch: ^taken} = Repo.one!(Claim)
    assert Claims.epoch("agent", "a1") == taken
    assert {:ok, %Claim{epoch: after_release}} = Claims.acquire("agent", "a1", org.id)
    assert after_release > taken
  end

  @tag :capture_log
  test "a process that lost its claim reads, but writes nothing", %{org: org} do
    {:ok, claim} = Claims.acquire("agent", "a2", org.id)
    Claims.hold(claim)
    audit = fn -> Bree.Audit.record!(org.id, "test.effect") end

    audit.()
    assert Repo.aggregate(Bree.Audit.Event, :count) == 1

    # Outside the holder: another instance takes it over.
    Task.async(fn ->
      Repo.put_org(org.id)
      give(claim, instance(1))
    end)
    |> Task.await()

    assert_raise Lost, ~r/no longer owns agent a2/, fn -> audit.() end

    assert_raise Lost, fn ->
      Repo.transact(fn ->
        Bree.Audit.record!(org.id, "test.effect")
        {:ok, nil}
      end)
    end

    assert Repo.aggregate(Bree.Audit.Event, :count) == 1
    Claims.release(claim)
  end

  @tag :capture_log
  test "a process whose instance has lapsed writes nothing, though nobody took its claim", %{
    org: org
  } do
    {:ok, claim} = Claims.acquire("agent", "a4", org.id)
    lapsed = instance(60)
    give(claim, lapsed)
    %{rows: [[epoch]]} = Repo.query!("SELECT epoch FROM coordinator_claims WHERE key = 'a4'")
    Claims.fence([%{claim | instance_id: lapsed, epoch: epoch}])

    assert_raise Lost, fn -> Bree.Audit.record!(org.id, "test.effect") end
    Claims.fence([])
  end

  describe "a draining instance" do
    setup do
      :persistent_term.put({Instance, :draining}, true)
      on_exit(fn -> :persistent_term.put({Instance, :draining}, false) end)
    end

    test "claims nothing, and isn't ready for traffic", %{org: org} do
      assert :taken = Claims.acquire("agent", "a3", org.id)
      refute Instance.ready?()
      conn = Plug.Test.conn(:get, "/readyz") |> BreeWeb.Endpoint.call([])
      assert conn.status == 503
      assert (Plug.Test.conn(:get, "/livez") |> BreeWeb.Endpoint.call([])).status == 200
    end
  end

  test "an instance that isn't draining is ready" do
    assert (Plug.Test.conn(:get, "/readyz") |> BreeWeb.Endpoint.call([])).status == 200
  end

  describe "an instance" do
    setup do
      previous = Application.get_env(:bree, Instance)
      Application.put_env(:bree, Instance, heartbeat_ms: 50, lease_ms: 15_000)
      on_exit(fn -> Application.put_env(:bree, Instance, previous || []) end)
    end

    # Instances keep their rows over a connection of their own, outside the test's transaction.
    defp sql(query, id) do
      {:ok, conn} =
        Bree.Repo.Postgres.config()
        |> Keyword.take(~w(hostname port username password database)a)
        |> Postgrex.start_link()

      %{rows: rows} = Postgrex.query!(conn, query, [Ecto.UUID.dump!(id)])
      GenServer.stop(conn)
      rows
    end

    defp heartbeat(id), do: sql("SELECT heartbeat_at FROM core_instances WHERE id = $1", id)

    test "that's draining isn't one to hand anything to" do
      pid = start_supervised!({Instance, name: :successor_instance})
      %{id: id} = :sys.get_state(pid)
      assert id in Enum.map(Instance.successors(), & &1.id)
      refute Instance.id() in Enum.map(Instance.successors(), & &1.id)

      :ok = Instance.drain(:successor_instance)
      refute id in Enum.map(Instance.successors(), & &1.id)
      refute Instance.draining?()
    end

    test "keeps its heartbeat, and removes itself when it stops" do
      pid = start_supervised!({Instance, name: :test_instance})
      %{id: id} = :sys.get_state(pid)
      refute id == Instance.id()
      [[first]] = heartbeat(id)
      Process.sleep(150)
      [[later]] = heartbeat(id)
      assert NaiveDateTime.compare(later, first) == :gt

      stop_supervised!(:test_instance)
      assert heartbeat(id) == []
    end

    @tag :capture_log
    test "stops once its heartbeat has lapsed, not to come back as the same one" do
      Process.flag(:trap_exit, true)
      {:ok, pid} = Instance.start_link(name: :lapsing_instance)
      %{id: id} = :sys.get_state(pid)

      sql(
        "UPDATE core_instances SET heartbeat_at = now() - interval '1 minute' WHERE id = $1",
        id
      )

      assert_receive {:EXIT, ^pid, {:shutdown, :expired}}, 2_000
    end
  end
end
