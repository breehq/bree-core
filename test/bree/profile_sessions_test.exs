defmodule Bree.ProfileSessionsTest do
  use Bree.DataCase, async: false

  @moduletag :capture_log

  alias Bree.{Agents, Conversations, Profiles, Repo, Runner, Scope, TestApp}
  alias Bree.Agents.Provisioner

  setup {Mox, :set_mox_global}

  setup do
    TestApp.quiet_agents()
    on_exit(&TestApp.stop_agents/0)
    test = self()
    Mox.stub(Bree.SubstrateMock, :delete_actor, fn _, _ -> {:ok, %{}} end)
    Mox.stub(Bree.RunnerMock, :info, fn _ -> {:ok, %{"features" => []}} end)

    Mox.stub(Bree.RunnerMock, :put_session, fn _, body ->
      send(test, {:session, body}) && {:ok, %{}}
    end)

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

    org
  end

  defp session(c, delegates) do
    attrs = %{"display_name" => "Sam", "instructions" => "Help.", "delegates" => delegates}
    {:ok, version} = Profiles.publish(c.owner, "support", nil, attrs)

    agent =
      c.org
      |> Agents.create_agent!(nil, "front")
      |> Agents.update_agent!(profile_version_id: version.id)

    {:ok, _rules, session} = Provisioner.plan(agent)
    {{c.org.atespace, agent.sandbox_name}, session}
  end

  test "only a profile that doesn't delegate replaces the harness's prompt", c do
    assert {_, %{system_prompt_mode: "override"}} = session(c, false)
    {_, delegating} = session(c, true)
    refute Map.has_key?(delegating, :system_prompt_mode)
  end

  test "a runner that can't replace the prompt gets no session, never an appended one", c do
    {target, session} = session(c, false)
    assert {:error, %{error: "unsupported_runner"}} = Runner.put_session(target, session)
    refute_received {:session, _}

    Mox.stub(Bree.RunnerMock, :info, fn _ ->
      {:ok, %{"features" => ["system_prompt_mode"]}}
    end)

    assert {:ok, _} = Runner.put_session(target, session)
    assert_received {:session, %{system_prompt_mode: "override"}}
  end

  defp publish!(c, name, overrides \\ %{}, app \\ nil) do
    attrs = Map.merge(%{"display_name" => "Sam", "instructions" => "Help."}, overrides)
    {:ok, version} = Profiles.publish(c.owner, name, app, attrs)
    version
  end

  defp activate!(c, name, number \\ 1, app \\ nil),
    do: {:ok, _} = Profiles.activate(c.owner, name, app, number)

  defp chosen(c, attrs, scope \\ nil) do
    with {:ok, conversation} <- Conversations.create(scope || c.owner, attrs),
         do: {:ok, conversation.front_agent.profile_version_id}
  end

  test "a conversation takes the channel's profile, the one asked for, the default, then bree",
       c do
    assert {:ok, nil} = chosen(c, %{})

    default = publish!(c, "default-one")
    asked = publish!(c, "asked", %{"model" => "opus"})
    channel = publish!(c, "channel")
    for name <- ~w(default-one asked channel), do: activate!(c, name)
    {:ok, _} = Profiles.put_default(c.owner, "default-one")
    {:ok, _} = Profiles.put_channel(c.owner, "C123", "channel")

    assert chosen(c, %{}) == {:ok, default.id}
    assert chosen(c, %{channel: "C999"}) == {:ok, default.id}
    assert chosen(c, %{profile: "asked"}) == {:ok, asked.id}
    assert chosen(c, %{profile: "bree"}) == {:ok, nil}
    assert chosen(c, %{channel: "C123"}) == {:ok, channel.id}
    assert chosen(c, %{profile: "nope"}) == {:error, :not_found}

    {:ok, conversation} = Conversations.create(c.owner, %{profile: "asked"})
    assert conversation.front_agent.model == "opus"

    {:ok, _} = Profiles.put_channel(c.owner, "C123", "bree")
    assert chosen(c, %{channel: "C123"}) == {:ok, nil}
  end

  test "only an owner starts a conversation on a version that isn't active", c do
    v1 = publish!(c, "support")
    v2 = publish!(c, "support")
    activate!(c, "support")
    {_, member} = Bree.Fixtures.member!(c.org, "bob")
    member = Scope.new(c.org, member)

    assert chosen(c, %{profile: "support", version: 1}, member) == {:ok, v1.id}
    assert chosen(c, %{profile: "support", version: 2}, member) == {:error, :not_an_owner}
    assert chosen(c, %{profile: "support", version: 2}) == {:ok, v2.id}
    assert chosen(c, %{profile: "support", version: 3}) == {:error, :no_version}
  end

  test "an app's conversation takes the profile its assertion names, else the default", c do
    key = TestApp.key()
    app = TestApp.register!(c.owner, key, %{"profiles" => ["helper", "unpublished"]})
    helper = publish!(c, "helper", %{}, app.name)
    activate!(c, "helper", 1, app.name)
    default = publish!(c, "ours")
    activate!(c, "ours")
    {:ok, _} = Profiles.put_default(c.owner, "ours")
    publish!(c, "unregistered", %{}, app.name)
    activate!(c, "unregistered", 1, app.name)

    front = fn resource, overrides ->
      overrides = Map.put(overrides, "resource", %{"id" => resource, "audience" => "staff"})

      with {:ok, %{conversation_id: id}} <- TestApp.exchange(app, c.org, key, overrides),
           do: {:ok, Conversations.of_app(c.org.id, id).front_agent.profile_version_id}
    end

    assert front.("a", %{"profile" => "helper"}) == {:ok, helper.id}
    assert front.("b", %{}) == {:ok, default.id}
    assert front.("c", %{"profile" => "unpublished"}) == {:error, {:claim, :profile}}
    assert front.("d", %{"profile" => "unregistered"}) == {:error, {:claim, :profile}}
    assert front.("c", %{}) == {:ok, default.id}
  end

  test "a profile that doesn't delegate fails to start on an old runner, and says why", c do
    publish!(c, "support")
    activate!(c, "support")

    {:ok, conversation} = Conversations.create(c.owner, %{profile: "support"})
    front = conversation.front_agent
    Agents.subscribe(front.id)
    {:ok, _} = Conversations.say(c.owner, conversation, "hello")

    assert_receive {:message, id}, 1_000
    assert failed(front, id) =~ "too old"
    refute_received {:session, _}
  end

  defp failed(agent, id) do
    case Agents.get_message(agent.id, id) do
      %{status: "failed", error: error} ->
        error

      _ ->
        receive do
          {:message, ^id} -> failed(agent, id)
        after
          2_000 -> flunk("the message didn't fail")
        end
    end
  end
end
