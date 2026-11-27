defmodule Bree.ToolsOfferTest do
  use ExUnit.Case, async: true

  alias Bree.Tools.{Context, Tool}
  alias Bree.Agents.Agent

  defp ctx(kind, repo \\ nil), do: %Context{agent: %Agent{kind: kind}, org: nil, repository: repo}

  test "a tool is offered to the kinds of agent it names" do
    assert Tool.offered?(Bree.Tools.Git.OpenPullRequest, ctx("task"))
    refute Tool.offered?(Bree.Tools.Git.OpenPullRequest, ctx("front"))
    assert Tool.offered?(Bree.Tools.Tasks.StartTask, ctx("front"))
    refute Tool.offered?(Bree.Tools.Tasks.StartTask, ctx("task"))

    assert Tool.offered?(Bree.Tools.Whoami, ctx("front")) and
             Tool.offered?(Bree.Tools.Whoami, ctx("task"))
  end

  test "and its own rule can narrow it, such as to a repository" do
    tool = Bree.TestTools.InRepository
    assert Tool.offered?(tool, ctx("task", %Bree.Git.Repository{path: "acme/api"}))
    refute Tool.offered?(tool, ctx("task", %Bree.Git.Repository{path: "acme/web"}))
    refute Tool.offered?(tool, ctx("task"))
    refute Tool.offered?(tool, ctx("front", %Bree.Git.Repository{path: "acme/api"}))
  end
end
