defmodule Bree.ProfileSessionsTest do
  use Bree.DataCase, async: false

  @moduletag :capture_log

  alias Bree.{Agents, FakeRunner, Profiles, Repo, Runner, TestApp}
  alias Bree.Agents.Provisioner

  setup do
    start_supervised!(FakeRunner)
    previous = Application.get_env(:bree, Runner)
    Application.put_env(:bree, Runner, impl: FakeRunner)
    on_exit(fn -> Application.put_env(:bree, Runner, previous) end)

    org = TestApp.org!()
    Repo.put_org(org.org.id)

    {:ok, _} =
      Bree.Secrets.put(org.owner, "anthropic", "anthropic_oauth_token", "sk-ant-oat-test")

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
    assert FakeRunner.sessions() == %{}

    FakeRunner.features(["system_prompt_mode"])
    assert {:ok, _} = Runner.put_session(target, session)
    assert [%{system_prompt_mode: "override"}] = Map.values(FakeRunner.sessions())
  end
end
