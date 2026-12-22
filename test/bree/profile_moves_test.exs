defmodule Bree.ProfileMovesTest do
  use BreeWeb.ConnCase, async: false

  @moduletag :capture_log

  import Ecto.Query
  alias Bree.{Agents, Conversations, FakeRunner, Profiles, Repo, TestApp}
  alias Bree.Agents.{Agent, Run}
  alias Bree.Audit.Event

  setup {Mox, :set_mox_global}

  setup do
    start_supervised!(FakeRunner)
    FakeRunner.features(["system_prompt_mode"])
    previous = Application.get_env(:bree, Bree.Runner)
    Application.put_env(:bree, Bree.Runner, impl: FakeRunner)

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
end
