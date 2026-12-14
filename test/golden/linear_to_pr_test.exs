defmodule Bree.Golden.LinearToPrTest do
  @moduledoc "Golden workflow 2: a Linear issue to a merged pull request, with the linear-to-pr reference extension. Linear is a fake reached through a connector and http.request."
  use Bree.GoldenCase

  alias Bree.Agents.Agent
  alias Bree.Tasks.Task

  @entry "reference/linear-to-pr/dist/src/index.js"

  defp sign(body),
    do: :crypto.mac(:hmac, :sha256, "whsec-linear-golden", body) |> Base.encode16(case: :lower)

  defp issue(labels, team \\ "ENG"),
    do:
      Jason.encode!(%{
        "type" => "Issue",
        "action" => "update",
        "data" => %{
          "id" => "issue-uuid-123",
          "identifier" => "ENG-123",
          "title" => "Signup fails for plus addresses",
          "description" => "Emails with + are rejected.",
          "team" => %{"key" => team},
          "labels" => Enum.map(labels, &%{"name" => &1})
        }
      })

  test "a labeled issue becomes a task, its pull request moves the issue to In Review, and the merge to Done",
       ctx do
    {:ok, _} = Bree.Secrets.put(ctx.scope, "linear-webhook", "secret", "whsec-linear-golden")

    {:ok, _} =
      Bree.Secrets.set(
        ctx.scope,
        "linear-api",
        "lin_api_golden",
        %{
          "egress" => %{
            "hosts" => ["api.linear.app"],
            "header" => "Authorization",
            "prefix" => "Bearer ",
            "for" => ["extensions"]
          }
        },
        grant: true
      )

    FakeAPI.answer(:golden_linear, fn _ ->
      {200, %{"data" => %{"issueUpdate" => %{"success" => true}}}}
    end)

    Bree.FakeRunner.hold_all()
    install(ctx, @entry)

    # A forged or unlabeled delivery does nothing; a labeled one starts the work.
    body = issue(["bree"])

    assert 401 =
             connector(
               ctx,
               "linear-to-pr",
               "linear",
               [{"linear-signature", "00ff"}, {"linear-delivery", "d-0"}],
               body
             )

    unlabeled = issue(["bug"])

    assert 202 =
             connector(
               ctx,
               "linear-to-pr",
               "linear",
               [{"linear-signature", sign(unlabeled)}, {"linear-delivery", "d-1"}],
               unlabeled
             )

    assert 202 =
             connector(
               ctx,
               "linear-to-pr",
               "linear",
               [{"linear-signature", sign(body)}, {"linear-delivery", "d-2"}],
               body
             )

    assert 200 =
             connector(
               ctx,
               "linear-to-pr",
               "linear",
               [{"linear-signature", sign(body)}, {"linear-delivery", "d-2"}],
               body
             )

    task = eventually(fn -> Repo.one(Task) end)
    assert task.title == "ENG-123: Signup fails for plus addresses"
    agent = Repo.get!(Agent, task.agent_id)
    [instructions] = eventually(fn -> prompts(ctx, agent) |> then(&(&1 != [] && &1)) end)
    assert instructions =~ "Emails with + are rejected."

    # The task opens a pull request: Linear hears about it.
    {:ok, opened} =
      as_agent(ctx, agent, "open_pull_request", %{
        "title" => "ENG-123: allow plus addresses",
        "body" => "Fixes ENG-123",
        "head" => "eng-123"
      })

    %{"number" => number} = Jason.decode!(opened)

    in_review =
      eventually(fn ->
        Enum.find(
          FakeAPI.calls(:golden_linear),
          &(&1.body["variables"]["stateId"] == "state-eng-in-review")
        )
      end)

    assert in_review.path == "/graphql"
    assert in_review.headers["authorization"] == "Bearer lin_api_golden"
    assert in_review.body["variables"]["issueId"] == "issue-uuid-123"
    assert in_review.body["variables"]["url"] =~ "/pull/#{number}"

    # Merged on GitHub: the issue is done, and so is the workflow instance.
    FakeGitHub.update_pull(number, &Map.merge(&1, %{"merged" => true, "state" => "closed"}))
    github(ctx, "pull_request", FakeGitHub.pull_event("closed", number))

    eventually(fn ->
      Enum.find(
        FakeAPI.calls(:golden_linear),
        &(&1.body["variables"]["stateId"] == "state-eng-done")
      )
    end)

    eventually(fn -> instance("linear:issue-uuid-123") == nil end)
    assert length(FakeAPI.calls(:golden_linear)) == 2
    assert Repo.aggregate(Task, :count) == 1
  end
end
