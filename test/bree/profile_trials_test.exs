defmodule Bree.ProfileTrialsTest do
  use BreeWeb.ConnCase, async: false

  @moduletag :capture_log

  import Ecto.Query
  alias Bree.{Activity, FakeRunner, Profiles, Repo, TestApp, Tools}
  alias Bree.Agents.Agent
  alias Bree.Conversations.Conversation
  alias Bree.Profiles.{Trial, Trials}
  alias Bree.Tools.Context

  setup {Mox, :set_mox_global}

  setup do
    start_supervised!(FakeRunner)
    FakeRunner.features(["system_prompt_mode"])
    previous = Application.get_env(:bree, Bree.Runner)
    Application.put_env(:bree, Bree.Runner, impl: Bree.RunnerMock)
    Mox.stub_with(Bree.RunnerMock, FakeRunner)

    on_exit(fn ->
      TestApp.stop_agents()
      Application.put_env(:bree, Bree.Runner, previous)
    end)

    Mox.stub(Bree.SubstrateMock, :create_actor, fn _, name, _ -> {:ok, %{name: name}} end)
    Mox.stub(Bree.SubstrateMock, :put_egress_policy, fn _, _, _ -> {:ok, %{}} end)
    Mox.stub(Bree.SubstrateMock, :suspend_actor, fn _, _, _ -> {:ok, %{}} end)
    Mox.stub(Bree.SubstrateMock, :delete_actor, fn _, _ -> {:ok, %{}} end)
    Mox.stub(Bree.SubstrateMock, :list_workers, fn -> {:ok, []} end)
    Mox.stub(Bree.SubstrateMock, :list_actors, fn _ -> {:ok, []} end)

    org = TestApp.org!()
    Repo.put_org(org.org.id)

    {:ok, _} =
      Bree.Secrets.put(org.owner, "anthropic", "anthropic_oauth_token", "sk-ant-oat-test")

    Repo.insert!(%Bree.Runtimes.Runtime{
      org_id: org.org.id,
      status: "ready",
      template: "sandbox-test",
      spec_digest: "test"
    })

    Map.put(org, :token, Bree.Fixtures.token!(org.user, ~w(read write setup)))
  end

  defp api(c, method, path, body \\ nil) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> c.token)
    |> put_req_header("bree-org", c.org.slug)
    |> put_req_header("content-type", "application/json")
    |> dispatch(@endpoint, method, "/api/v0" <> path, body && Jason.encode!(body))
  end

  defp publish!(c, name, app, instructions) do
    attrs = %{"display_name" => "Sam", "instructions" => instructions}
    {:ok, version} = Profiles.publish(c.owner, name, app, attrs)
    version
  end

  defp two_versions!(c, name \\ "support", app \\ nil) do
    publish!(c, name, app, "First.")
    {:ok, _} = Profiles.activate(c.owner, name, app, 1)
    publish!(c, name, app, "Second.")
  end

  @cases [%{name: "refund", context: "Order 7 is late.", message: "Where is it?"}]

  defp trial(c, body),
    do: api(c, :post, "/profiles/support/trials", Map.merge(%{version: 2, cases: @cases}, body))

  defp wait_until(fun, tries \\ 300) do
    cond do
      value = fun.() ->
        value

      tries == 0 ->
        flunk("condition not met")

      true ->
        receive do
        after
          10 -> wait_until(fun, tries - 1)
        end
    end
  end

  defp finished!(c, id) do
    wait_until(fn ->
      %{"trial" => %{"cases" => cases} = trial} =
        api(c, :get, "/profiles/support/trials/#{id}") |> json_response(200)

      sides = Enum.flat_map(cases, &[&1["version"], &1["active"]])
      Enum.all?(sides, &(&1["status"] == "completed")) && trial
    end)
  end

  defp agents(trial_id) do
    Repo.all(
      from a in Agent,
        join: c in Conversation,
        on: c.id == a.conversation_id,
        where: c.trial_id == ^trial_id,
        order_by: a.profile_version_id
    )
  end

  defp offered(c, agent) do
    Repo.with_org(c.org.id, fn ->
      %Context{agent: agent, org: c.org, principal: c.owner.principal}
      |> Tools.list()
      |> Enum.map(&Tools.spec(&1).name)
      |> Enum.sort()
    end)
  end

  test "each case is answered by the version and the active one, out of the lists", c do
    v2 = two_versions!(c)
    cases = @cases ++ [%{name: "hello", message: "Hi."}]

    assert %{"trial" => %{"id" => id, "version" => 2, "active_version" => 1}} =
             trial(c, %{cases: cases}) |> json_response(201)

    assert %{"cases" => [refund, hello]} = finished!(c, id)
    assert refund["name"] == "refund" and hello["name"] == "hello"
    assert refund["version"]["answer"] =~ "Order 7 is late."
    assert refund["version"]["answer"] =~ "Where is it?"
    refute hello["active"]["answer"] =~ "Order 7"

    ids = for one <- [refund, hello], side <- ~w(version active), do: one[side]["conversation_id"]
    assert length(Enum.uniq(ids)) == 4

    versions = agents(id) |> Enum.map(& &1.profile_version_id) |> Enum.frequencies()
    assert versions[v2.id] == 2 and map_size(versions) == 2

    assert %{"conversations" => []} = api(c, :get, "/conversations") |> json_response(200)
    for one <- ids, do: assert(api(c, :get, "/conversations/#{one}") |> json_response(404))
    assert %{conversations: []} = Activity.snapshot(c.org)
  end

  test "a trial offers only the tools it names, and none when it names none", c do
    two_versions!(c)
    %{"trial" => %{"id" => id}} = trial(c, %{}) |> json_response(201)
    finished!(c, id)

    for agent <- agents(id), do: assert(offered(c, agent) == [])

    %{"trial" => %{"id" => named}} = trial(c, %{tools: ["whoami"]}) |> json_response(201)
    finished!(c, named)

    for agent <- agents(named) do
      assert offered(c, agent) == ["whoami"]

      Repo.with_org(c.org.id, fn ->
        ctx = %Context{agent: agent, org: c.org, principal: c.owner.principal}
        assert {:error, _} = Tools.call(ctx, "bree_help", %{})
      end)
    end
  end

  test "moving open conversations leaves trials on their versions", c do
    two_versions!(c)
    %{"trial" => %{"id" => id}} = trial(c, %{}) |> json_response(201)
    finished!(c, id)
    {:ok, _} = Profiles.activate(c.owner, "support", nil, 2, move_open: true)
    assert Enum.all?(agents(id), &(&1.pending_move == nil))
  end

  test "only an owner may try a version, and the request is checked whole", c do
    two_versions!(c)
    {user, principal} = Bree.Fixtures.member!(c.org, "bob#{System.unique_integer([:positive])}")
    bob = %{c | token: Bree.Fixtures.token!(user, ~w(read write setup))}
    assert trial(bob, %{}) |> json_response(403)

    assert {:error, :not_an_owner} =
             Trials.start(Bree.Scope.new(c.org, principal), "support", nil, %{})

    machine = %{c.owner | principal: %{c.owner.principal | kind: "service"}}
    assert {:error, :not_an_owner} = Trials.start(machine, "support", nil, %{})

    for body <- [
          %{version: 1},
          %{cases: []},
          %{cases: @cases ++ @cases},
          %{cases: [%{name: "x"}]},
          %{tools: "whoami"}
        ] do
      assert trial(c, body) |> json_response(422)
    end

    assert trial(c, %{version: 9}) |> json_response(404)
    assert api(c, :get, "/profiles/support/trials/nope") |> json_response(404)
    assert Repo.aggregate(Trial, :count) == 0
    assert Repo.aggregate(Conversation, :count) == 0
  end

  defp app!(c) do
    key = TestApp.key()
    app = TestApp.register!(c.owner, key, %{"profiles" => ["desk"]})
    two_versions!(c, "desk", app.name)
    publish!(c, "desk", app.name, "Third.")
    {app, key}
  end

  defp exchange(c, {app, key}, overrides),
    do: TestApp.exchange(app, c.org, key, Map.merge(%{"profile" => "desk"}, overrides))

  defp version_of_conversation(id) do
    Repo.one(
      from a in Agent,
        join: v in Bree.Profiles.Version,
        on: v.id == a.profile_version_id,
        where: a.conversation_id == ^id,
        select: {v.number, a.trial_tools}
    )
  end

  test "an app's assertion names a version only while a trial allows it", c do
    app = app!(c)
    {registered, _} = app

    assert {:error, {:claim, :version}} = exchange(c, app, %{"version" => 2})

    body = %{version: 2, app: registered.name, tools: ["whoami"]}

    assert %{"trial" => %{"id" => id, "cases" => []}} =
             api(c, :post, "/profiles/desk/trials", body) |> json_response(201)

    {:ok, %{conversation_id: usual}} = exchange(c, app, %{})
    {:ok, %{conversation_id: tried}} = exchange(c, app, %{"version" => 2})
    {:ok, %{conversation_id: active}} = exchange(c, app, %{"version" => 1})

    assert length(Enum.uniq([usual, tried, active])) == 3
    assert version_of_conversation(tried) == {2, ["whoami"]}
    assert version_of_conversation(active) == {1, ["whoami"]}
    assert version_of_conversation(usual) == {1, nil}
    assert {:ok, %{conversation_id: ^tried}} = exchange(c, app, %{"version" => 2})
    assert {:ok, %{conversation_id: ^usual}} = exchange(c, app, %{})

    assert {:error, {:claim, :version}} = exchange(c, app, %{"version" => 3})
    assert {:error, {:claim, :version}} = exchange(c, app, %{"version" => "2"})

    assert {:error, {:claim, :version}} =
             exchange(c, app, %{"version" => 2, "profile" => :none})

    assert %{conversations: [], app_conversations: [only]} = Activity.snapshot(c.org)
    assert only.id == usual

    Repo.update_all(where(Trial, id: ^id), set: [expires_at: DateTime.utc_now()])
    assert {:error, {:claim, :version}} = exchange(c, app, %{"version" => 2})
  end

  test "an app's conversation moves too, and its token still works", c do
    {registered, _} = app = app!(c)
    {:ok, %{conversation_id: id, access_token: token}} = exchange(c, app, %{})
    agent = fn -> Repo.get_by!(Agent, conversation_id: id, kind: "front") end

    say = fn body ->
      %{"message" => %{"id" => message}} =
        build_conn()
        |> put_req_header("authorization", "Bearer " <> token)
        |> post("/api/v0/app/conversation/messages", %{"body" => body})
        |> json_response(202)

      wait_until(fn ->
        match?(%{status: "inserted"}, Bree.Agents.get_message(agent.().id, message)) and
          not Bree.Agents.busy?(agent.().id)
      end)
    end

    say.("hello")
    before = agent.()
    {:ok, v2} = Profiles.activate(c.owner, "desk", registered.name, 2, move_open: true)
    say.("again")

    moved = agent.()
    assert {moved.id, moved.app_id} == {before.id, registered.id}
    assert moved.profile_version_id == v2.id
    assert moved.sandbox_name != before.sandbox_name
    assert [prompt] = FakeRunner.prompts({c.org.atespace, moved.sandbox_name})
    assert inspect(prompt) =~ "hello"
  end

  test "an organization that used profiles can still be deleted", c do
    two_versions!(c)
    %{"trial" => %{"id" => id}} = trial(c, %{}) |> json_response(201)
    finished!(c, id)
    TestApp.stop_agents()

    Repo.system(fn -> Repo.delete!(c.org) end)

    assert Repo.system(fn -> Repo.aggregate(Bree.Profiles.Version, :count) end) == 0
    assert Repo.system(fn -> Repo.aggregate(Trial, :count) end) == 0
  end
end
