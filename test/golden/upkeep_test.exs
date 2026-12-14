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

  test "Monday's tick fans out per repository, keeps to the task budget, and tells a task when CI fails",
       ctx do
    Bree.FakeRunner.hold_all()
    install(ctx, @entry)

    # Nothing happens before the tick.
    upkeep =
      eventually(fn ->
        Repo.one(from a in Bree.Extensions.WorkflowInstance, where: a.type == "upkeep")
      end)

    [timer] =
      Repo.all(from t in Bree.Extensions.Timer, where: t.workflow_instance_id == ^upkeep.id)

    assert timer.kind == "schedule"
    assert Date.day_of_week(DateTime.to_date(timer.fire_at)) == 1 and timer.fire_at.hour == 9
    assert Repo.all(Task) == []

    advance(ctx, DateTime.diff(timer.fire_at, Bree.Clock.now(), :millisecond) + 1_000)

    # One task at a time, across both nodes: whichever repository wins the slot starts, the other waits.
    first = eventually(fn -> Repo.one(Task) end)
    assert first.title == "Update dependencies"
    first_path = Repo.get!(Bree.Git.Repository, first.repository_id).path
    other_path = if first_path == "acme/api", do: "acme/web", else: "acme/api"

    eventually(fn ->
      instance("repo:" <> other_path) && instance("repo:" <> other_path).state != nil
    end)

    Process.sleep(500)
    assert task(other_path) == nil

    # The task opens its pull request; CI fails on it, and the task hears it should split.
    agent = Repo.get!(Agent, first.agent_id)
    eventually(fn -> prompts(ctx, agent) != [] end)

    {:ok, opened} =
      as_agent(ctx, agent, "open_pull_request", %{
        "title" => "Update dependencies",
        "body" => "Weekly upkeep",
        "head" => "upkeep"
      })

    %{"number" => number} = Jason.decode!(opened)
    repo_id = if first_path == "acme/api", do: 555, else: 556

    eventually(fn ->
      Repo.one(
        from k in "extension_workflow_instance_keys",
          where: k.key == ^"pr:#{repo_id}##{number}",
          select: k.key
      )
    end)

    github(ctx, "check_suite", FakeGitHub.check_suite(number, "failure"))
    eventually(fn -> Enum.any?(prompts(ctx, agent), &(&1 =~ "Split the pull request")) end)

    # The steered run ends; the budget frees up, and the other repository's turn comes when it retries.
    eventually(fn -> Repo.reload(first).status == "idle" end)
    advance(ctx, 120_000)
    second = eventually(fn -> task(other_path) end)
    assert second.title == "Update dependencies"
    assert Repo.get!(Bree.Accounts.Principal, second.requested_by_id).kind == "extension"

    # The next week's tick is already set.
    [next] =
      Repo.all(
        from t in Bree.Extensions.Timer,
          where: t.workflow_instance_id == ^upkeep.id and t.kind == "schedule"
      )

    assert DateTime.diff(next.fire_at, timer.fire_at, :day) == 7
  end
end
