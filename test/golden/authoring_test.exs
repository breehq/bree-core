defmodule Bree.Golden.AuthoringTest do
  @moduledoc """
  Golden workflow 0: an agent builds a workflow from a request. A task agent
  finds what it needs through MCP (the guide, the event types the
  organization receives, real samples with their payload paths); the
  extension it wrote is proposed, an owner approves its permissions in
  Slack, and it runs.
  """
  use Bree.GoldenCase

  alias Bree.Agents.Agent
  alias Bree.Extensions.Version

  @entry "template/extensions/review-reminder/dist/src/index.js"

  test "an agent discovers events and samples, the owner approves in Slack, and the workflow runs",
       ctx do
    Bree.FakeRunner.hold_all()

    # Real events the organization has received.
    FakeGitHub.open_pull(3, %{
      "requested_reviewers" => [%{"login" => "grace"}],
      "body" => "Contact ada@acme.test about this."
    })

    github(ctx, "pull_request", FakeGitHub.pull_event("opened", 3))

    eventually(fn ->
      Repo.exists?(from e in Bree.Events.Event, where: e.type == "pull_request")
    end)

    # Someone asks for a workflow; a task agent works on it and looks around through MCP.
    {:ok, task} =
      Bree.Tasks.start(ctx.ada, %{
        title: "Review reminders",
        intent:
          "When a pull request in acme/api has waited a day for review, ping the reviewers in #eng.",
        repository: "acme/api"
      })

    agent = Repo.get!(Agent, task.agent_id)
    eventually(fn -> prompts(ctx, agent) != [] end)
    offered = tools(ctx, agent)

    assert Enum.all?(
             ~w(extension_guide list_event_types event_samples list_extensions extension_deliveries),
             &(&1 in offered)
           )

    {:ok, guide} = as_agent(ctx, agent, "extension_guide", %{})
    assert guide =~ "Writing a Bree extension"
    {:ok, types} = as_agent(ctx, agent, "list_event_types", %{})

    assert %{"actions" => ["opened"], "count" => 1} =
             Enum.find(
               Jason.decode!(types)["types"],
               &(&1["source"] == "github" and &1["type"] == "pull_request")
             )

    {:ok, samples} =
      as_agent(ctx, agent, "event_samples", %{"source" => "github", "type" => "pull_request"})

    %{"samples" => [sample], "paths" => paths} = Jason.decode!(samples)
    assert sample["payload"]["pull_request"]["number"] == 3
    assert sample["payload"]["pull_request"]["body"] =~ "[redacted]"
    refute sample["payload"]["pull_request"]["body"] =~ "ada@acme.test"
    assert "pull_request.requested_reviewers[].login: string" in paths
    {:ok, installed} = as_agent(ctx, agent, "list_extensions", %{})
    assert Jason.decode!(installed)["extensions"] == []

    # The extension is merged and its worker registered: owners are asked, in Slack.
    worker = Worker.start(@entry)
    {:ok, version, new} = Bree.Extensions.register_url(ctx.scope, worker.url, worker.secret)
    assert version.status == "pending"

    assert Enum.any?(new, fn {area, text} ->
             area == "Slack" and text =~ "post in" and text =~ "C0ENG000000"
           end)

    dm =
      eventually(fn ->
        Enum.find(slack_posts(), &(&1["channel"] == "UADA" and &1["text"] =~ "review-reminder"))
      end)

    assert dm["text"] =~ "post in" and dm["text"] =~ "C0ENG000000"
    [{"Approve", approve, _}, {"Decline", _decline, _}] = eventually(fn -> buttons_in(dm) end)

    # Only an owner's click counts: Grace is a member.
    200 = click(ctx, "UGRACE", approve, version.id, channel: "DGRACE")
    eventually(fn -> Enum.any?(slack_posts(), &(&1["text"] =~ "Only an owner")) end)
    assert Repo.get!(Version, version.id).status == "pending"

    200 = click(ctx, "UADA", approve, version.id, channel: "DADA")
    eventually(fn -> Repo.get!(Version, version.id).status == "active" end)
    {:ok, installed} = as_agent(ctx, agent, "list_extensions", %{})

    assert [%{"name" => "review-reminder", "status" => "active"}] =
             Jason.decode!(installed)["extensions"]

    # It runs: a pull request waiting a day for Grace's review pings her in #eng.
    FakeGitHub.open_pull(4, %{"requested_reviewers" => [%{"login" => "grace"}]})
    github(ctx, "pull_request", FakeGitHub.pull_event("opened", 4))
    eventually(fn -> instance("pr:555#4") && instance("pr:555#4").state != nil end)
    advance(ctx, 86_400_000 + 60_000)
    ping = eventually(fn -> Enum.find(slack_posts(), &(&1["channel"] == "C0ENG000000")) end)
    assert ping["text"] =~ "<@UGRACE>"
    assert ping["text"] =~ "acme/api#4"

    # And the agent can see what it did.
    eventually(fn ->
      {:ok, deliveries} =
        as_agent(ctx, agent, "extension_deliveries", %{
          "extension" => "review-reminder",
          "key" => "pr:555#4"
        })

      [%{"deliveries" => ds}] = Jason.decode!(deliveries)["workflow_instances"]

      Enum.any?(
        ds,
        &(&1["subscription"] == "remind" and &1["status"] == "done" and
            &1["calls"] == ["1. slack.post (done)"])
      )
    end)
  end

  defp buttons_in(post) do
    for %{"type" => "actions", "elements" => els} <- Jason.decode!(post["blocks"] || "[]"),
        el <- els,
        do: {el["text"]["text"], el["action_id"], el["value"]}
  end
end
