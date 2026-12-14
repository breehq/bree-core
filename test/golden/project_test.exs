defmodule Bree.Golden.ProjectTest do
  @moduledoc """
  Golden workflow 6: a project carried from request to merge, with the
  project reference extension: an orchestrator agent that makes one decision
  per event through tools that enforce the project's rules, a task per
  repository, a gate on every push, a review panel of three agents, and a
  merge only when everything holds.
  """
  use Bree.GoldenCase

  alias Bree.Agents.Agent
  alias Bree.Tasks.Task

  @entry "reference/project/dist/src/index.js"

  defp runs(name) do
    Repo.all(
      from r in "extension_agent_runs",
        where: r.name == ^name,
        order_by: r.inserted_at,
        select: type(r.agent_id, :binary_id)
    )
    |> Enum.map(&Repo.get!(Agent, &1))
  end

  # Waits for the `n`th run of `name` and its first prompt.
  defp run(ctx, name, n) do
    agent = eventually(fn -> Enum.at(runs(name), n - 1) end)
    eventually(fn -> prompts(ctx, agent) != [] end)
    agent
  end

  defp respond(ctx, agent, answer),
    do: {:ok, _} = as_agent(ctx, agent, "respond", %{"answer" => answer})

  test "the orchestrator starts a task, the gate and panel pass its pull request, and it merges and finishes, within the rules",
       ctx do
    Bree.FakeRunner.hold_all()
    install(ctx, @entry)

    github(ctx, "issue_comment", %{
      "action" => "created",
      "issue" => %{
        "number" => 5,
        "title" => "Allow plus addresses",
        "body" => "Signup rejects a+b@x.com"
      },
      "comment" => %{
        "id" => 1,
        "body" => "/bree project please fix this",
        "user" => %{"login" => "ada"}
      }
    })

    # Decision 1: the orchestrator starts the implementer, once.
    o1 = run(ctx, "orchestrate", 1)
    assert "project__start_task" in tools(ctx, o1)

    assert {:error, msg} =
             as_agent(ctx, o1, "project__start_task", %{
               "repository" => "acme/other",
               "instructions" => "x",
               "note" => "n"
             })

    assert msg =~ "only in"

    {:ok, _} =
      as_agent(ctx, o1, "project__start_task", %{
        "repository" => "acme/api",
        "instructions" => "Allow + in emails.",
        "note" => "Started the implementer."
      })

    assert {:error, msg} = as_agent(ctx, o1, "project__wait", %{"note" => "again"})
    assert msg =~ "one decision per turn"
    respond(ctx, o1, %{"decision" => "start_task"})

    task = eventually(fn -> Repo.one(Task) end)
    implementer = Repo.get!(Agent, task.agent_id)
    eventually(fn -> prompts(ctx, implementer) != [] end)

    # The implementer opens a pull request: the gate reads it.
    {:ok, opened} =
      as_agent(ctx, implementer, "open_pull_request", %{
        "title" => "Allow plus addresses",
        "body" => "Fixes #5",
        "head" => "plus"
      })

    %{"number" => number} = Jason.decode!(opened)
    pr = "acme/api##{number}"
    gate = run(ctx, "gate", 1)
    respond(ctx, gate, %{"verdict" => "pass", "reason" => "Does what was asked."})

    # Decision 2: merging is refused until the panel approves and CI is green.
    o2 = run(ctx, "orchestrate", 2)
    assert {:error, msg} = as_agent(ctx, o2, "project__merge", %{"pr" => pr, "note" => "n"})
    assert msg =~ "merge only when"

    {:ok, _} =
      as_agent(ctx, o2, "project__request_review", %{
        "pr" => pr,
        "note" => "Gate passed; asking the panel."
      })

    respond(ctx, o2, %{"decision" => "request_review"})

    # The panel: two seats with separate briefs, then a lead who posts one review.
    seat_a = run(ctx, "seat_a", 1)
    seat_b = run(ctx, "seat_b", 1)
    refute hd(prompts(ctx, seat_b)) =~ "Signup rejects"
    respond(ctx, seat_a, %{"verdict" => "approve", "findings" => []})
    respond(ctx, seat_b, %{"verdict" => "approve", "findings" => ["a nit"]})
    lead = run(ctx, "lead", 1)
    respond(ctx, lead, %{"verdict" => "approve", "summary" => "Approved by the panel."})
    [review] = eventually(fn -> FakeGitHub.reviews(number) |> then(&(&1 != [] && &1)) end)
    assert review["body"] =~ "Approved by the panel."

    # Decision 3 (after the review): wait for CI.
    o3 = run(ctx, "orchestrate", 3)
    {:ok, _} = as_agent(ctx, o3, "project__wait", %{"note" => "Waiting for CI."})
    respond(ctx, o3, %{"decision" => "wait"})

    # CI is green. Decision 4: merge.
    github(ctx, "check_suite", FakeGitHub.check_suite(number, "success"))
    o4 = run(ctx, "orchestrate", 4)

    {:ok, _} =
      as_agent(ctx, o4, "project__merge", %{"pr" => pr, "note" => "Everything holds; merging."})

    respond(ctx, o4, %{"decision" => "merge"})

    [{_, merge}] =
      eventually(fn ->
        FakeGitHub.calls("PUT", ~r{/pulls/#{number}/merge}) |> then(&(&1 != [] && &1))
      end)

    assert merge["sha"] == FakeGitHub.pull(number)["head"]["sha"]

    # GitHub says it's merged. Decision 5: finish, with a summary on the issue.
    github(ctx, "pull_request", FakeGitHub.pull_event("closed", number))
    o5 = run(ctx, "orchestrate", 5)

    {:ok, _} =
      as_agent(ctx, o5, "project__finish", %{
        "summary" => "Plus addresses work.",
        "note" => "Done."
      })

    respond(ctx, o5, %{"decision" => "finish"})

    [{_, comment}] =
      eventually(fn ->
        FakeGitHub.calls("POST", ~r{/issues/5/comments}) |> then(&(&1 != [] && &1))
      end)

    assert comment["body"] =~ "Plus addresses work."
    eventually(fn -> instance("project:555#5") == nil end)

    # Each decision was published to the activity feed, and audited.
    assert Repo.aggregate(
             from(e in Bree.Audit.Event, where: e.action == "extension.published"),
             :count
           ) >= 5
  end
end
