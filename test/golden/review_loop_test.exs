defmodule Bree.Golden.ReviewLoopTest do
  @moduledoc "Golden workflow 1: the pull request review loop, with the review-loop reference extension."
  use Bree.GoldenCase

  alias Bree.Agents.Agent
  alias Bree.Tasks.Task

  @entry "reference/review-loop/dist/src/index.js"

  defp run_agents,
    do: Repo.all(from a in Agent, where: a.kind == "run", order_by: a.inserted_at)

  defp respond(ctx, agent, answer),
    do: {:ok, _} = as_agent(ctx, agent, "respond", %{"answer" => answer})

  test "a pull request is reviewed, fixed by a task, re-reviewed after CI, nudged when quiet, and let go when merged",
       ctx do
    install(ctx, @entry)
    review_loop(ctx)
  end

  test "the same loop with the extension Bree built from the organization's repository, in a sandbox of its own",
       ctx do
    [version] = install_hosted(ctx, ["reference/review-loop"])
    assert version.origin == "build"
    review_loop(ctx)

    # Every delivery and tool call reached the worker through its sandbox's runner.
    worker = Repo.get_by!(Bree.Extensions.HostedWorker, version_id: version.id)
    proxied = Bree.FakeRunner.proxied({ctx.org.atespace, worker.sandbox_name})
    assert Enum.count(proxied, &match?({:post, 8080, "/review-loop/handle"}, &1)) >= 5
    assert {:post, 8080, "/review-loop/tool"} in proxied
  end

  defp review_loop(ctx) do
    Bree.FakeRunner.hold_all()

    # A member opens a pull request: a workflow instance starts and asks a reviewer.
    FakeGitHub.open_pull(42)
    github(ctx, "pull_request", FakeGitHub.pull_event("opened", 42))
    eventually(fn -> instance("pr:555#42") end)
    [review1] = eventually(fn -> match?([_], run_agents()) && run_agents() end)
    [prompt] = eventually(fn -> prompts(ctx, review1) |> then(&(&1 != [] && &1)) end)
    assert prompt =~ "review-loop extension"
    assert prompt =~ "respond"

    respond(ctx, review1, %{
      "verdict" => "changes",
      "summary" => "The change needs a test.",
      "findings" => [
        %{
          "path" => "lib/app.ex",
          "line" => 3,
          "body" => "Add a test for this.",
          "severity" => "major"
        }
      ]
    })

    # Bree requests changes on GitHub and starts a fixup task, as the extension.
    [r1] = eventually(fn -> FakeGitHub.reviews(42) |> then(&(&1 != [] && &1)) end)
    assert r1["event"] == "REQUEST_CHANGES"
    assert [%{"path" => "lib/app.ex"}] = r1["comments"]

    task = eventually(fn -> Repo.one(Task) end)
    assert Repo.get!(Bree.Accounts.Principal, task.requested_by_id).kind == "extension"
    assert task.pull_request == 42
    fixer = Repo.get!(Agent, task.agent_id)
    [instructions] = eventually(fn -> prompts(ctx, fixer) |> then(&(&1 != [] && &1)) end)
    assert instructions =~ "Add a test for this."

    # The fixup task reports through the extension's own tools.
    offered = tools(ctx, fixer)
    assert "review-loop__report_fixup" in offered
    assert "review-loop__ready_for_review" in offered

    assert {:error, refusal} =
             as_agent(ctx, fixer, "review-loop__ready_for_review", %{"summary" => "done"})

    assert refusal =~ "report"

    {:ok, _} =
      as_agent(ctx, fixer, "review-loop__report_fixup", %{
        "addressed" => [%{"finding" => "r1-1", "note" => "Added a test."}]
      })

    {:ok, _} =
      as_agent(ctx, fixer, "review-loop__ready_for_review", %{"summary" => "Added a test."})

    # The fixup's push: the git gateway records the commit as the task's, then GitHub tells Bree.
    sha2 = FakeGitHub.sha(42, 2)
    FakeGitHub.update_pull(42, &put_in(&1, ["head", "sha"], sha2))
    :ok = Bree.Extensions.Actions.Origins.pushed(ctx.org.id, task.id, "555", [sha2])

    github(
      ctx,
      "pull_request",
      FakeGitHub.pull_event("synchronize", 42, %{
        "after" => sha2,
        "sender" => %{"login" => "bree-test[bot]", "type" => "Bot"}
      })
    )

    # The task's work ends; the workflow instance waits for CI on the new head.
    {:ok, _} = Bree.Tasks.message(Repo.reload(task), ctx.ada, "That's all, thanks.", "human")
    eventually(fn -> instance("pr:555#42").state["phase"] == "awaiting_ci" end)

    github(ctx, "check_suite", FakeGitHub.check_suite(42, "success"))
    [_, review2] = eventually(fn -> match?([_, _], run_agents()) && run_agents() end)
    eventually(fn -> prompts(ctx, review2) != [] end)

    respond(ctx, review2, %{
      "verdict" => "approve",
      "summary" => "Looks good now.",
      "findings" => []
    })

    [_, r2] =
      eventually(fn -> match?([_, _], FakeGitHub.reviews(42)) && FakeGitHub.reviews(42) end)

    assert r2["event"] == "COMMENT"
    eventually(fn -> instance("pr:555#42").state["phase"] == "green" end)
    assert instance("pr:555#42").state["round"] == 2

    # Two quiet days later, the author hears in Slack that it's ready to merge.
    advance(ctx, 2 * 86_400_000 + 60_000)

    dm =
      eventually(fn ->
        Enum.find(slack_posts(), &(&1["channel"] == "UADA" and &1["text"] =~ "quiet"))
      end)

    assert dm["text"] =~ "approved and green"

    # Merged: the workflow instance is done.
    FakeGitHub.update_pull(42, &Map.merge(&1, %{"merged" => true, "state" => "closed"}))
    github(ctx, "pull_request", FakeGitHub.pull_event("closed", 42))
    eventually(fn -> instance("pr:555#42") == nil end)

    # Nothing failed, and the work happened on both nodes.
    assert Repo.all(from a in Bree.Extensions.WorkflowInstance, where: a.status == "parked") == []

    nodes =
      Repo.all(
        from j in "oban_jobs",
          where: like(j.worker, "%ExtensionDeliver"),
          select: fragment("?[1]", j.attempted_by)
      )

    assert length(Enum.uniq(nodes)) == 2, "deliveries ran on #{inspect(Enum.uniq(nodes))}"
  end

  test "a review agent that never answers escalates to a person in Slack, who takes it from there",
       ctx do
    install(ctx, @entry)
    FakeGitHub.open_pull(7)
    github(ctx, "pull_request", FakeGitHub.pull_event("opened", 7))

    # The reviewer finished without answering: the workflow instance is told, and asks a person.
    {text, [{"Take a look", action_id, "take-a-look"}]} =
      eventually(fn ->
        Enum.find(slack_buttons("C0123456789"), fn {_t, buttons} -> buttons != [] end)
      end)

    assert text =~ "acme/api#7"
    assert text =~ "the review agent failed"

    # Grace clicks: she's asked to review on GitHub, and the Slack message says so.
    200 = click(ctx, "UGRACE", action_id, "take-a-look")
    eventually(fn -> FakeGitHub.calls("POST", ~r{/pulls/7/requested_reviewers}) != [] end)

    [{_, %{"reviewers" => ["grace"]}}] =
      FakeGitHub.calls("POST", ~r{/pulls/7/requested_reviewers})

    assert eventually(fn ->
             Bree.TestSlack.calls("chat.update")
             |> Enum.find(&(&1["text"] =~ "Grace is taking a look"))
           end)
  end
end
