defmodule BreeWeb.ActivityApiTest do
  use BreeWeb.ConnCase, async: false

  import Mox
  alias Bree.{Activity, Fixtures}

  setup :set_mox_global

  setup do
    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Bree.Activity.Watchers),
          do: DynamicSupervisor.terminate_child(Bree.Activity.Watchers, pid)
    end)
  end

  setup do
    {:ok, org} = Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})
    {ada, _} = Fixtures.member!(org, "ada", "owner")
    {bob, _} = Fixtures.member!(org, "bob")
    stub(Bree.SubstrateMock, :list_actors, fn _ -> {:ok, []} end)
    stub(Bree.SubstrateMock, :list_workers, fn -> {:ok, []} end)
    %{org: org, ada: ada, bob: bob}
  end

  defp api(user) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> Fixtures.token!(user, ~w(read)))
    |> put_req_header("bree-org", "acme")
    |> put_req_header("accept", "application/x-ndjson, application/json")
  end

  test "an owner gets a snapshot, then events as they happen", %{org: org, ada: ada} do
    Task.start(fn ->
      Process.sleep(200)
      Activity.publish(org.id, "slack.message", %{from: "Ada", text: "hi"})
    end)

    lines =
      ada
      |> api()
      |> get("/api/v0/activity?wait=1")
      |> response(200)
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)

    assert [
             %{"type" => "snapshot", "snapshot" => %{"organization" => %{"slug" => "acme"}}}
             | rest
           ] = lines

    assert Enum.any?(
             rest,
             &match?(
               %{"type" => "event", "event" => %{"kind" => "slack.message", "text" => "hi"}},
               &1
             )
           )
  end

  test "a member who isn't an owner can't follow it", %{bob: bob} do
    assert bob |> api() |> get("/api/v0/activity?wait=1") |> json_response(403)
  end
end
