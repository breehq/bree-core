defmodule Bree.Tools.Git.OpenPullRequest do
  @moduledoc false
  @behaviour Bree.Tools.Tool

  @impl true
  def name, do: "open_pull_request"

  @impl true
  def description,
    do:
      "Pull request: opens one in your task's repository, as the person you're working for. " <>
        "Push `head` first. Returns the pull request's number and URL."

  @impl true
  def input_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "title" => %{"type" => "string", "description" => "A short title"},
        "body" => %{"type" => "string", "description" => "What changed and why"},
        "head" => %{"type" => "string", "description" => "The pushed branch with the change"},
        "base" => %{
          "type" => "string",
          "description" =>
            "The branch to merge into; the repository's default branch when left out"
        }
      },
      "required" => ["title", "body", "head"]
    }

  @impl true
  def catalog,
    do: %{
      section: :repositories,
      when: "After pushing a branch, to propose the change for review.",
      keywords: ["pr", "pull request", "merge request", "propose", "review", "github"]
    }

  @impl true
  def agents, do: [:task]

  @impl true
  def call(%{principal: nil}, _args),
    do: {:error, "no one has sent you work, so there is no one to open a pull request for"}

  def call(ctx, %{"title" => title, "body" => body, "head" => head} = args) do
    task =
      Bree.Repo.with_org(ctx.org.id, fn ->
        Bree.Repo.get_by!(Bree.Tasks.Task, agent_id: ctx.agent.id)
      end)

    attrs = %{title: title, body: body, head: head}
    attrs = if is_binary(args["base"]), do: Map.put(attrs, :base, args["base"]), else: attrs

    case Bree.Git.open_pull_request(task, ctx.principal, attrs) do
      {:ok, pr} ->
        Bree.Repo.with_org(ctx.org.id, fn -> Bree.Tasks.pull_request_opened(task, pr, head) end)
        {:ok, %{number: pr.number, url: pr.url}}

      {:error, message} ->
        {:error, message}
    end
  end
end
