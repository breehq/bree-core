defmodule Bree.Catalog.Requirement do
  @moduledoc """
  What a capability needs from the organization before an agent may use it
  (ADR 0013): a connection or a setting. A tool that names one is offered
  only while it's met; the catalog says what's missing and the command an
  owner runs to set it up.
  """

  import Ecto.Query
  alias Bree.Repo

  @type t :: :slack | :git | :repository | :network_requests | {:mcp_link, String.t()}

  @typedoc "Where a requirement is checked: an organization, the agent's kind and its repository."
  @type where :: %{org_id: Ecto.UUID.t(), kind: String.t(), repository: map | nil}

  @all [:slack, :git, :repository, :network_requests]

  def all, do: @all

  @spec met?(t, where) :: boolean
  def met?(:slack, %{org_id: org_id}),
    do: exists?(org_id, from(c in Bree.Slack.Connection, where: c.status == "active"))

  def met?(:git, %{org_id: org_id}), do: exists?(org_id, Bree.Git.Connection)
  def met?(:repository, %{org_id: org_id}), do: exists?(org_id, Bree.Git.Repository)

  def met?(:network_requests, %{org_id: org_id, kind: kind, repository: repo}),
    do: Bree.Network.Requests.enabled_for?(org_id, kind, repo)

  @doc "What the requirement is, in a few words."
  @spec describe(t) :: String.t()
  def describe(:slack), do: "a Slack workspace connected to the organization"
  def describe(:git), do: "a git provider connection (GitHub)"
  def describe(:repository), do: "a repository added to the organization"

  def describe(:network_requests),
    do: "an owner letting this kind of agent ask for network access"

  def describe({:mcp_link, server}),
    do: "the person the agent acts for linking their account at the #{server} MCP server"

  @doc "Who meets it: an owner, or the person the agent acts for."
  @spec by(t) :: :owner | :person
  def by({:mcp_link, _}), do: :person
  def by(_), do: :owner

  @doc "The command that meets it."
  @spec setup(t, where | nil) :: String.t()
  def setup({:mcp_link, server}, _), do: "bree mcp link #{server}"
  def setup(:slack, _), do: "bree slack connect"
  def setup(:git, _), do: "bree auth link github, then bree git connect github"
  def setup(:repository, _), do: "bree git repos add <owner/name>"

  def setup(:network_requests, %{org_id: org_id, kind: kind, repository: repo}) do
    restricted? = Bree.Network.settings(org_id).request_repositories != []
    repo_flag = if restricted? and repo, do: " --repository #{repo.path}", else: ""
    "bree network requests enable --kind #{kind}" <> repo_flag
  end

  def setup(:network_requests, _), do: "bree network requests enable --kind <front|task|run>"

  defp exists?(org_id, queryable) do
    Repo.with_org(org_id, fn ->
      Repo.exists?(from(q in queryable, where: q.org_id == ^org_id))
    end)
  end
end
