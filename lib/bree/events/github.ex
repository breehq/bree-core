defmodule Bree.Events.GitHub do
  @moduledoc """
  GitHub webhook deliveries as events (ADR 0030): the payload verbatim, the
  connected repository it concerns as its resource, and who caused it. An
  event about a repository the organization didn't connect isn't recorded.

  Causation, in order: an object or commit an extension made (its review,
  comment or pull request, a commit its task pushed), then the member the
  sender's GitHub login belongs to, then nobody known: the sender is named
  as external.
  """

  import Ecto.Query
  alias Bree.{Events, Repo}
  alias Bree.Git.Repository
  alias Bree.Extensions.Actions.{Origins, People}

  @doc "Records the delivery as an event for the connection's organization, inside the caller's transaction."
  def record(connection_id, delivery_id, event, payload) do
    with %{"id" => repo_id} when is_integer(repo_id) or is_binary(repo_id) <-
           payload["repository"],
         %Repository{} = repo <-
           Repo.one(
             from r in Repository,
               where: r.connection_id == ^connection_id and r.external_id == ^to_string(repo_id)
           ) do
      Events.record(repo.org_id, %{
        source: "github",
        type: event,
        action: action(payload),
        source_delivery_id: delivery_id,
        resources: %{
          "repository" => %{"id" => repo.external_id, "path" => repo.path, "bree_id" => repo.id}
        },
        causation: causation(repo, event, payload),
        headers: %{"x-github-event" => event, "x-github-delivery" => delivery_id},
        payload: payload
      })
    else
      _ -> :skipped
    end
  end

  defp action(%{"action" => a}) when is_binary(a), do: a
  defp action(_), do: nil

  @doc "Who caused a GitHub event about `repo`."
  def causation(%Repository{} = repo, event, payload) do
    login = get_in(payload, ["sender", "login"])
    external = if login, do: %{"provider" => "github", "login" => login}, else: nil

    case extension_origin(repo, event, payload) do
      %{} = origin ->
        %{
          "principal" => %{
            "kind" => "extension",
            "handle" => "ext-" <> origin.extension,
            "member" => true
          },
          "external" => external,
          "extension" => origin.extension,
          "workflow_instance_id" => origin.workflow_instance_id,
          "task_id" => task_of(origin),
          "event_id" => origin.event_id,
          "hops" => origin.hops
        }

      nil ->
        %{"principal" => member(repo.org_id, login, payload), "external" => external, "hops" => 0}
    end
  end

  defp task_of(%{tools: [task_id]}) when is_binary(task_id), do: task_id
  defp task_of(_), do: nil

  defp member(_org_id, nil, _), do: nil

  defp member(org_id, login, payload) do
    cond do
      get_in(payload, ["sender", "type"]) == "Bot" ->
        nil

      p = People.find(org_id, %{"github_login" => login}) ->
        %{"id" => p.id, "kind" => "human", "handle" => p.handle, "member" => true}

      true ->
        %{"kind" => "human", "member" => false}
    end
  end

  # The object the event is about, if an extension made it.
  defp extension_origin(repo, event, payload) do
    r = repo.external_id

    candidates =
      case event do
        "pull_request_review" ->
          [{"github_review", "#{r}:#{get_in(payload, ["review", "id"])}"}]

        "pull_request_review_comment" ->
          [{"github_comment", "#{r}:#{get_in(payload, ["comment", "id"])}"}]

        "issue_comment" ->
          [{"github_comment", "#{r}:#{get_in(payload, ["comment", "id"])}"}]

        "pull_request" ->
          pull_request_candidates(r, payload)

        "push" ->
          [{"github_commit", "#{r}:#{payload["after"]}"}]

        "issues" ->
          [{"github_issue", "#{r}:#{get_in(payload, ["issue", "id"])}"}]

        _ ->
          []
      end

    Enum.find_value(candidates, fn {kind, ref} -> Origins.find(repo.org_id, kind, ref) end)
  end

  defp pull_request_candidates(r, payload) do
    # A fork's pull request is never an extension's, whatever commit it carries.
    head_repo = get_in(payload, ["pull_request", "head", "repo", "id"])
    base_repo = get_in(payload, ["repository", "id"])

    if head_repo != base_repo, do: [], else: same_repository_candidates(r, payload)
  end

  defp same_repository_candidates(r, payload) do
    case payload["action"] do
      "synchronize" ->
        [{"github_commit", "#{r}:#{payload["after"]}"}]

      "opened" ->
        [
          {"github_pull", "#{r}:#{get_in(payload, ["pull_request", "id"])}"},
          {"github_commit", "#{r}:#{get_in(payload, ["pull_request", "head", "sha"])}"}
        ]

      _ ->
        []
    end
  end
end
