defmodule Bree.Golden.UpkeepTest do
  @moduledoc "Golden workflow 4: scheduled dependency upkeep, with the upkeep reference extension: a schedule, fan-out by emit, a task budget, and CI failures steering the task."
  use Bree.GoldenCase

  alias Bree.Agents.Agent
  alias Bree.Tasks.Task

  @entry "reference/upkeep/dist/src/index.js"

  defp task(path) do
    repo = Repo.one(from r in Bree.Git.Repository, where: r.path == ^path)
    Repo.one(from t in Task, where: t.repository_id == ^repo.id)
  end

  test "Monday's tick fans out per repository, waits for the task budget, and tells a task when CI fails",
       ctx do
    Bree.FakeRunner.hold_all()
    install(ctx, @entry)

    # Nothing happens before the tick.
    upkeep =
      eventually(fn -> Repo.one(from a in Bree.Extensions.Actor, where: a.type == "upkeep") end)

    [timer] = Repo.all(from t in Bree.Extensions.Timer, where: t.actor_id == ^upkeep.id)
    assert timer.kind == "schedule"
    assert Date.day_of_week(DateTime.to_date(timer.fire_at)) == 1 and timer.fire_at.hour == 9
    assert Repo.all(Task) == []

    advance(ctx, DateTime.diff(timer.fire_at, Bree.Clock.now(), :millisecond) + 1_000)

    # One task at a time: acme/api starts, acme/web waits for the budget.
    api = eventually(fn -> task("acme/api") end)
    assert api.title == "Update dependencies"
    eventually(fn -> actor("repo:acme/web") && actor("repo:acme/web").state != nil end)
    assert task("acme/web") == nil

    # The api task opens its pull request; CI fails on it, and the task hears it should split.
    agent = Repo.get!(Agent, api.agent_id)
    eventually(fn -> prompts(ctx, agent) != [] end)

    {:ok, opened} =
      as_agent(ctx, agent, "open_pull_request", %{
        "title" => "Update dependencies",
        "body" => "Weekly upkeep",
        "head" => "upkeep"
      })

    %{"number" => number} = Jason.decode!(opened)

    eventually(fn ->
      Repo.one(
        from k in "extension_actor_keys", where: k.key == ^"pr:555##{number}", select: k.key
      )
    end)

    github(ctx, "check_suite", FakeGitHub.check_suite(number, "failure"))
    eventually(fn -> Enum.any?(prompts(ctx, agent), &(&1 =~ "Split the pull request")) end)

    # The steered run ends; the budget frees up, and acme/web's turn comes when it retries.
    eventually(fn -> Repo.reload(api).status == "idle" end)
    advance(ctx, 120_000)
    web = eventually(fn -> task("acme/web") end)
    assert web.title == "Update dependencies"
    assert Repo.get!(Bree.Accounts.Principal, web.requested_by_id).kind == "extension"

    # The next week's tick is already set.
    [next] =
      Repo.all(
        from t in Bree.Extensions.Timer, where: t.actor_id == ^upkeep.id and t.kind == "schedule"
      )

    assert DateTime.diff(next.fire_at, timer.fire_at, :day) == 7
  end
end
