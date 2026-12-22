defmodule Bree.ProfileMovesTest do
  use BreeWeb.ConnCase, async: false

  @moduletag :capture_log

  import Ecto.Query
  alias Bree.{Agents, Conversations, FakeRunner, Profiles, Repo, TestApp}
  alias Bree.Agents.{Agent, Run}
  alias Bree.Approvals
  alias Bree.Tools
  alias Bree.Tools.Context
  alias Bree.Audit.Event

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

  defp publish!(c, overrides \\ %{}) do
    attrs = Map.merge(%{"display_name" => "Sam", "instructions" => "Help."}, overrides)
    {:ok, version} = Profiles.publish(c.owner, "support", nil, attrs)
    version
  end

  defp activate!(c, number),
    do: {:ok, _} = Profiles.activate(c.owner, "support", nil, number)

  defp start!(c) do
    {:ok, conversation} = Conversations.create(c.owner, %{profile: "support"})
    conversation
  end

  defp say!(c, conversation, body) do
    {:ok, message} = Conversations.say(c.owner, conversation, body)
    message
  end

  defp front(conversation), do: Repo.get!(Agent, conversation.front_agent.id)
  defp target(c, agent), do: {c.org.atespace, agent.sandbox_name}

  defp wait_until(fun, tries \\ 200) do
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

  defp answered!(conversation, message) do
    wait_until(fn ->
      agent = front(conversation)
      if Bree.Agents.Server.whereis(agent.id) == nil, do: Bree.Agents.Sweeper.sweep()

      match?(%{status: "inserted"}, Agents.get_message(agent.id, message.id)) and
        not Agents.busy?(agent.id)
    end)

    front(conversation)
  end

  test "every run records the profile and version it ran on", c do
    publish!(c)
    activate!(c, 1)
    conversation = start!(c)
    agent = answered!(conversation, say!(c, conversation, "hello"))

    assert [%Run{profile_version_id: id}] = Agents.recent_runs(agent.id, 5)
    assert id == agent.profile_version_id

    assert %{"runs" => [%{"profile" => "support", "version" => 1, "withdrawn" => false}]} =
             api(c, :get, "/conversations/#{conversation.id}") |> json_response(200)

    assert [%{data: %{"profile" => "support", "version" => 1}}] =
             Repo.all(from e in Event, where: e.action == "run.started")

    {:ok, plain} = Conversations.create(c.owner)
    answered!(plain, say!(c, plain, "hello"))

    assert %{"runs" => [%{"profile" => "bree", "version" => nil}]} =
             api(c, :get, "/conversations/#{plain.id}") |> json_response(200)
  end

  defp kill(server) do
    ref = Process.monitor(server)
    Process.exit(server, :kill)
    assert_receive {:DOWN, ^ref, :process, ^server, :killed}
  end

  defp moving(c) do
    publish!(c)
    activate!(c, 1)
    conversation = start!(c)
    agent = answered!(conversation, say!(c, conversation, "hello"))
    v2 = publish!(c, %{"instructions" => "Second."})
    {:ok, _} = Profiles.activate(c.owner, "support", nil, 2, move_open: true)
    {conversation, agent, v2}
  end

  defp moved!(c, conversation, message, old, v2) do
    agent = answered!(conversation, message)
    assert agent.id == old.id
    assert agent.profile_version_id == v2.id
    assert agent.sandbox_name != old.sandbox_name

    wait_until(fn ->
      agent = front(conversation)
      agent.previous_sandbox == nil and agent.next_sandbox == nil
    end)

    assert FakeRunner.sessions()[agent.sandbox_name].system_prompt =~ "Second."
    assert [_] = FakeRunner.prompts(target(c, old))
    {agent, FakeRunner.prompts(target(c, agent))}
  end

  defp block(test, tag) do
    send(test, {tag, self()})

    receive do
      :go -> :ok
    end
  end

  test "a conversation keeps its version until it's moved", c do
    publish!(c)
    activate!(c, 1)
    conversation = start!(c)
    agent = answered!(conversation, say!(c, conversation, "hello"))
    publish!(c, %{"instructions" => "Second."})
    activate!(c, 2)

    later = answered!(conversation, say!(c, conversation, "again"))
    assert later.sandbox_name == agent.sandbox_name
    assert later.profile_version_id == agent.profile_version_id
  end

  test "a move gives the conversation a new session with what was said, once", c do
    test = self()

    Mox.stub(Bree.SubstrateMock, :delete_actor, fn _, name ->
      send(test, {:deleted, name})
      {:ok, %{}}
    end)

    {conversation, old, v2} = moving(c)
    message = say!(c, conversation, "again")
    {agent, [first]} = moved!(c, conversation, message, old, v2)

    assert first =~ "so don't act on it again"
    assert first =~ "> From #{c.owner.principal.name}:\n> \n> hello"
    assert first =~ "> You answered:\n> \n> echo: "
    assert String.ends_with?(first, "From #{c.owner.principal.name}:\n\nagain")
    old_name = old.sandbox_name
    assert_receive {:deleted, ^old_name}

    answered!(conversation, say!(c, conversation, "third"))
    assert [_, third] = FakeRunner.prompts(target(c, agent))
    refute third =~ "so don't act on it again"

    assert Repo.all(from m in Bree.Conversations.Message, select: m.conversation_id)
           |> Enum.uniq() ==
             [conversation.id]

    assert [%{data: %{"from" => 1, "to" => 2}, outcome: "ok"}] =
             Repo.all(from e in Event, where: e.action == "agent.profile_moved")

    assert [2, 2, 1] =
             Repo.all(from r in Run, order_by: [desc: r.started_at])
             |> then(&(Profiles.labels(Enum.map(&1, fn r -> r.profile_version_id end)) && &1))
             |> Enum.map(fn r ->
               Profiles.labels([r.profile_version_id])[r.profile_version_id].version
             end)
  end

  test "a move waits for the run under way to end", c do
    publish!(c)
    activate!(c, 1)
    conversation = start!(c)
    say!(c, conversation, "hold")
    agent = wait_until(fn -> Agents.open_run(front(conversation).id) && front(conversation) end)
    v2 = publish!(c, %{"instructions" => "Second."})
    {:ok, _} = Profiles.activate(c.owner, "support", nil, 2, move_open: true)
    message = say!(c, conversation, "again")
    server = Bree.Agents.Server.whereis(agent.id)
    wait_until(fn -> :sys.get_state(server).held end)

    assert Agents.get_message(agent.id, message.id).status == "queued"
    assert [_] = FakeRunner.prompts(target(c, agent))

    Bree.Runner.put_epoch(FakeRunner.epoch(target(c, agent)))

    {:ok, _} =
      Bree.Runner.send_acp(target(c, agent), %{
        id: "release",
        method: "session/prompt",
        params: %{prompt: [%{type: "text", text: "release"}]}
      })

    wait_until(fn -> Agents.get_message(agent.id, message.id).status == "inserted" end)
    moved = front(conversation)
    assert moved.sandbox_name != agent.sandbox_name
    assert moved.profile_version_id == v2.id
    assert [_] = FakeRunner.prompts(target(c, moved))
  end

  for {crash, tag} <- [
        {"while the new sandbox is made", :create_actor},
        {"while the new session is configured", :put_session}
      ] do
    test "a move interrupted #{crash} leaves the old session, then is made", c do
      test = self()
      {conversation, old, v2} = moving(c)

      case unquote(tag) do
        :create_actor ->
          Mox.stub(Bree.SubstrateMock, :create_actor, fn _, name, _ ->
            block(test, :blocked)
            {:ok, %{name: name}}
          end)

        :put_session ->
          Mox.stub(Bree.RunnerMock, :put_session, fn t, body ->
            block(test, :blocked)
            FakeRunner.put_session(t, body)
          end)
      end

      first = say!(c, conversation, "one")
      second = say!(c, conversation, "two")
      assert_receive {:blocked, _}, 2_000

      agent = front(conversation)
      assert agent.sandbox_name == old.sandbox_name
      assert agent.acp_session_id == old.acp_session_id
      assert agent.profile_version_id == old.profile_version_id
      assert agent.next_profile_version_id == v2.id
      assert Agents.get_message(agent.id, first.id).status == "queued"

      assert {%{profile_version_id: making}, _} =
               Bree.Agents.Lookup.by_sandbox(c.org.atespace, agent.next_sandbox)

      assert making == v2.id

      Mox.stub(Bree.SubstrateMock, :create_actor, fn _, name, _ -> {:ok, %{name: name}} end)
      Mox.stub(Bree.RunnerMock, :put_session, &FakeRunner.put_session/2)

      Mox.stub(Bree.SubstrateMock, :delete_actor, fn _, name ->
        send(test, {:deleted, name})
        {:ok, %{}}
      end)

      kill(Bree.Agents.Server.whereis(agent.id))
      answered!(conversation, second)
      {moved, [one, two]} = moved!(c, conversation, first, old, v2)
      assert moved.sandbox_name != agent.next_sandbox
      assert_received {:deleted, abandoned} when abandoned == agent.next_sandbox
      assert one =~ "so don't act on it again" and String.ends_with?(one, "\n\none")
      assert String.ends_with?(two, "\n\ntwo") and not (two =~ "so don't act on it again")
    end
  end

  test "a move interrupted before the old sandbox is deleted leaves only the new session", c do
    test = self()
    {conversation, old, v2} = moving(c)
    old_name = old.sandbox_name

    Mox.stub(Bree.SubstrateMock, :delete_actor, fn _, name ->
      if name == old_name, do: block(test, :blocked)
      {:ok, %{}}
    end)

    message = say!(c, conversation, "again")
    assert_receive {:blocked, server}, 2_000

    agent = front(conversation)
    assert agent.sandbox_name != old_name
    assert agent.previous_sandbox == old_name
    assert agent.profile_version_id == v2.id
    assert Bree.Agents.Lookup.by_sandbox(c.org.atespace, old_name) == nil
    assert Agents.get_message(agent.id, message.id).status == "queued"

    Mox.stub(Bree.SubstrateMock, :delete_actor, fn _, name ->
      send(test, {:deleted, name})
      {:ok, %{}}
    end)

    kill(server)
    {_, [only]} = moved!(c, conversation, message, old, v2)
    assert only =~ "so don't act on it again"
    assert_received {:deleted, ^old_name}
  end

  test "a move interrupted as the first message is sent repeats the same message", c do
    test = self()
    {conversation, old, v2} = moving(c)

    Mox.stub(Bree.RunnerMock, :send_acp, fn t, request ->
      result = FakeRunner.send_acp(t, request)
      if request[:method] == "session/prompt", do: block(test, :blocked)
      result
    end)

    message = say!(c, conversation, "again")
    assert_receive {:blocked, server}, 2_000

    agent = front(conversation)
    assert agent.owes_background
    assert Agents.get_message(agent.id, message.id).status == "queued"

    Mox.stub(Bree.RunnerMock, :send_acp, &FakeRunner.send_acp/2)
    kill(server)

    {moved, [sent, resent]} = moved!(c, conversation, message, old, v2)
    assert sent == resent
    refute moved.owes_background

    assert [key, key] =
             for(
               %{"message" => %{"params" => %{"idempotencyKey" => key}}} <-
                 FakeRunner.log(target(c, moved)),
               do: key
             )
  end

  test "a move that can't be made leaves the old session to answer", c do
    test = self()
    {conversation, old, _v2} = moving(c)
    FakeRunner.features([])

    Mox.stub(Bree.SubstrateMock, :delete_actor, fn _, name ->
      send(test, {:deleted, name})
      {:ok, %{}}
    end)

    agent = answered!(conversation, say!(c, conversation, "again"))
    assert agent.sandbox_name == old.sandbox_name
    assert agent.profile_version_id == old.profile_version_id
    assert agent.pending_move == nil and agent.next_sandbox == nil
    assert [_, _] = FakeRunner.prompts(target(c, agent))
    assert_received {:deleted, abandoned} when abandoned != agent.sandbox_name

    assert [%{outcome: "error"}] =
             Repo.all(from e in Event, where: e.action == "agent.profile_moved")
  end

  test "a failed first run in the new session never goes back to the old one", c do
    {conversation, old, v2} = moving(c)
    old_name = old.sandbox_name

    Mox.stub(Bree.SubstrateMock, :delete_actor, fn _, name ->
      if name == old_name,
        do: {:error, %Bree.Substrate.Error{status: 14, code: :unavailable, message: "down"}},
        else: {:ok, %{}}
    end)

    FakeRunner.fail_runs(1)
    message = say!(c, conversation, "again")

    agent =
      wait_until(fn ->
        agent = front(conversation)
        run = Agents.latest_run(agent.id)

        (run.status == "failed" and Agents.get_message(agent.id, message.id).status == "inserted") &&
          agent
      end)

    assert agent.profile_version_id == v2.id
    assert agent.sandbox_name != old_name
    later = answered!(conversation, say!(c, conversation, "more"))
    assert later.sandbox_name == agent.sandbox_name
  end

  defp withdraw(c, number, body \\ %{}),
    do: api(c, :post, "/profiles/support/versions/#{number}/withdraw", body)

  test "withdrawing the active version needs another named, and it never returns", c do
    publish!(c)
    publish!(c)
    activate!(c, 2)

    assert %{"message" => message} = withdraw(c, 2) |> json_response(422)
    assert message =~ "name another"
    assert withdraw(c, 2, %{activate: 2}) |> json_response(422)
    assert withdraw(c, 2, %{activate: 9}) |> json_response(404)

    assert %{"version" => %{"withdrawn_at" => at}} =
             withdraw(c, 2, %{activate: 1}) |> json_response(200)

    assert at

    assert %{"profile" => %{"active_version" => 1}} =
             api(c, :get, "/profiles/support") |> json_response(200)

    assert %{"message" => again} =
             api(c, :post, "/profiles/support/versions/2/activate", %{}) |> json_response(422)

    assert again =~ "withdrawn"
    assert withdraw(c, 1, %{activate: 2}) |> json_response(422)

    assert {:error, {:invalid, _}} =
             Conversations.create(c.owner, %{profile: "support", version: 2})
  end

  test "a withdrawn version's conversations move at their next message, and its work is marked",
       c do
    publish!(c)
    activate!(c, 1)
    conversation = start!(c)
    old = answered!(conversation, say!(c, conversation, "hello"))
    v2 = publish!(c, %{"instructions" => "Second."})
    withdraw(c, 1, %{activate: 2}) |> json_response(200)

    assert front(conversation).sandbox_name == old.sandbox_name

    assert %{"runs" => [%{"version" => 1, "withdrawn" => true}]} =
             api(c, :get, "/conversations/#{conversation.id}") |> json_response(200)

    message = say!(c, conversation, "again")
    {agent, [first]} = moved!(c, conversation, message, old, v2)
    assert first =~ "> A withdrawn version of this profile answered:"

    events =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> c.token)
      |> put_req_header("bree-org", c.org.slug)
      |> get("/api/v0/conversations/#{conversation.id}/events")
      |> response(200)
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)

    runs = Map.new(Agents.recent_runs(agent.id, 5), &{&1.id, &1.profile_version_id})
    in_runs = Enum.filter(events, & &1["run_id"])
    assert Enum.any?(in_runs, & &1["withdrawn"])

    for event <- in_runs do
      assert event["withdrawn"] == if(runs[event["run_id"]] != v2.id, do: true)
    end
  end

  test "a withdrawn version is never sent to when the new session can't be made", c do
    publish!(c)
    activate!(c, 1)
    conversation = start!(c)
    old = answered!(conversation, say!(c, conversation, "hello"))
    publish!(c, %{"instructions" => "Second."})
    withdraw(c, 1, %{activate: 2}) |> json_response(200)
    FakeRunner.features([])

    message = say!(c, conversation, "again")

    error =
      wait_until(fn ->
        message = Agents.get_message(old.id, message.id)
        message.status == "failed" && message.error
      end)

    assert error =~ "withdrawn"
    assert [_] = FakeRunner.prompts(target(c, old))
    assert front(conversation).sandbox_name == old.sandbox_name
  end

  test "a withdrawn version with none active takes no message until one is", c do
    publish!(c)
    {:ok, conversation} = Conversations.create(c.owner, %{profile: "support", version: 1})
    old = answered!(conversation, say!(c, conversation, "hello"))
    server = Bree.Agents.Server.whereis(old.id)
    withdraw(c, 1) |> json_response(200)
    message = say!(c, conversation, "again")

    wait_until(fn -> Agents.get_message(old.id, message.id).status == "failed" end)
    assert Agents.get_message(old.id, message.id).error =~ "no version of it is active"
    assert Bree.Agents.Server.whereis(old.id) == server
    assert [_] = FakeRunner.prompts(target(c, old))

    v2 = publish!(c, %{"instructions" => "Second."})
    activate!(c, 2)
    {_, [prompt]} = moved!(c, conversation, say!(c, conversation, "more"), old, v2)
    assert inspect(prompt) =~ "hello"
  end

  test "a sandbox made for a move no longer wanted is deleted", c do
    publish!(c)
    activate!(c, 1)
    conversation = start!(c)
    old = answered!(conversation, say!(c, conversation, "hello"))
    test = self()

    Mox.stub(Bree.SubstrateMock, :delete_actor, fn _, name ->
      send(test, {:deleted, name})
      {:ok, %{}}
    end)

    Agents.update_agent!(old, next_sandbox: "f-left", next_profile_version_id: nil)
    agent = answered!(conversation, say!(c, conversation, "again"))
    assert_received {:deleted, "f-left"}
    assert {agent.next_sandbox, agent.sandbox_name} == {nil, old.sandbox_name}
  end

  defp ask(c, conversation, args) do
    agent = front(conversation)
    ctx = %Context{agent: agent, org: c.org, principal: c.owner.principal}
    Tools.call(ctx, "request_profile_activation", args)
  end

  defp member(c) do
    {user, principal} = Bree.Fixtures.member!(c.org, "bob#{System.unique_integer([:positive])}")
    {Bree.Scope.new(c.org, principal), Bree.Fixtures.token!(user, ~w(read write setup))}
  end

  defp activation(c) do
    previous = Application.get_env(:bree, Bree.Tools)

    Application.put_env(:bree, Bree.Tools,
      tools: previous[:tools] ++ [Bree.Tools.RequestProfileActivation]
    )

    on_exit(fn -> Application.put_env(:bree, Bree.Tools, previous) end)
    publish!(c)
    activate!(c, 1)
    conversation = start!(c)
    publish!(c, %{"instructions" => "Second."})
    assert {:ok, told} = ask(c, conversation, %{"profile" => "support", "version" => 2})
    assert told =~ "Asked the owners"
    [approval] = Approvals.list(c.owner)
    {conversation, approval}
  end

  defp active(c) do
    %{"profile" => %{"active_version" => number}} =
      api(c, :get, "/profiles/support") |> json_response(200)

    number
  end

  test "an agent asks for activation and only an owner decides", c do
    {_, approval} = activation(c)
    assert approval.kind == "profile_activation"
    assert active(c) == 1

    {bob, token} = member(c)
    assert {:error, :not_an_owner} = Approvals.decide(bob, approval.id, {:approve, nil})
    assert {:error, :not_an_owner} = Approvals.decide(bob, approval.id, :decline)
    assert Profiles.Approvals.options(approval, bob.principal) == []
    assert Profiles.Approvals.options(approval, c.owner.principal) == ["approve"]

    assert api(%{c | token: token}, :post, "/approvals/#{approval.id}/approve", %{})
           |> json_response(404)

    narrow = Bree.Fixtures.token!(c.user, ~w(read write))

    assert api(%{c | token: narrow}, :post, "/approvals/#{approval.id}/approve", %{})
           |> json_response(403)

    assert active(c) == 1
    api(c, :post, "/approvals/#{approval.id}/approve", %{}) |> json_response(200)
    assert active(c) == 2
    assert Repo.reload(approval).status == "approved"
  end

  test "activating or withdrawing the version otherwise settles the request", c do
    {conversation, approval} = activation(c)
    withdraw(c, 2) |> json_response(200)
    assert Repo.reload(approval).status == "declined"
    assert {:error, refused} = ask(c, conversation, %{"profile" => "support", "version" => 2})
    assert refused =~ "withdrawn"

    publish!(c)
    assert {:ok, _} = ask(c, conversation, %{"profile" => "support", "version" => 3})
    [again] = Approvals.list(c.owner)
    activate!(c, 3)
    assert Repo.reload(again).status == "approved"
  end
end
