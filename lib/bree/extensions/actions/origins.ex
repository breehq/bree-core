defmodule Bree.Extensions.Actions.Origins do
  @moduledoc """
  What the core remembers about what an extension caused, so events about it
  carry the extension in their causation (ADR 0030): tasks it started, and
  GitHub objects it created (reviews, comments, pull requests).
  """

  import Ecto.Query
  alias Bree.Repo

  @doc "Records that `kind`/`ref` was caused by the context's workflow instance."
  def record(ctx, kind, ref, tools \\ []) do
    insert(%{
      org_id: ctx.org_id,
      extension_id: ctx.extension.id,
      workflow_instance_id: ctx.instance.id,
      kind: kind,
      ref: ref,
      tools: tools,
      event_id: ctx.event_id,
      hops: ctx.hops + 1
    })
  end

  @doc "Records an origin from its fields."
  def insert(o) do
    Repo.insert_all(
      "extension_origins",
      [
        %{
          id: Ecto.UUID.dump!(UUIDv7.generate()),
          org_id: Ecto.UUID.dump!(o.org_id),
          extension_id: Ecto.UUID.dump!(o.extension_id),
          workflow_instance_id: Ecto.UUID.dump!(o.workflow_instance_id),
          kind: o.kind,
          ref: to_string(o.ref),
          tools: o[:tools] || [],
          event_id: o[:event_id] && Ecto.UUID.dump!(o.event_id),
          hops: o[:hops] || 0,
          inserted_at: DateTime.utc_now()
        }
      ],
      on_conflict: :nothing
    )

    :ok
  end

  @doc """
  Records the commits a task pushed, so events about them name the task and,
  when an extension started it, the extension.
  """
  def pushed(org_id, task_id, repo_external_id, shas) do
    case find(org_id, "task", task_id) do
      nil ->
        :ok

      origin ->
        for sha <- shas,
            do:
              insert(%{
                org_id: org_id,
                extension_id: origin.extension_id,
                workflow_instance_id: origin.workflow_instance_id,
                kind: "github_commit",
                ref: "#{repo_external_id}:#{sha}",
                event_id: origin.event_id,
                hops: origin.hops,
                tools: [task_id]
              })

        :ok
    end
  end

  @doc "Records GitHub objects a write created."
  def record_github(ctx, repo, path, %{"id" => id} = body, _seq) when is_integer(id) do
    rest = String.replace_prefix(path, "/repos/" <> repo.path, "")

    kind =
      cond do
        rest =~ ~r{^/pulls/\d+/reviews} -> "github_review"
        rest =~ ~r{/comments} -> "github_comment"
        rest == "/pulls" -> "github_pull"
        rest == "/issues" -> "github_issue"
        rest =~ ~r{^/check-runs} -> "github_check_run"
        true -> nil
      end

    if kind, do: record(ctx, kind, "#{repo.external_id}:#{id}")

    if kind == "github_pull" and is_integer(body["number"]),
      do: record(ctx, "github_pull_number", "#{repo.external_id}##{body["number"]}")

    :ok
  end

  def record_github(_ctx, _repo, _path, _body, _seq), do: :ok

  @doc "The origin of `kind`/`ref` in the organization, or nil."
  def find(org_id, kind, ref) do
    Repo.one(
      from o in "extension_origins",
        join: e in "extensions",
        on: e.id == o.extension_id,
        where: o.org_id == type(^org_id, :binary_id) and o.kind == ^kind and o.ref == ^ref,
        select: %{
          extension_id: type(o.extension_id, :binary_id),
          extension: e.name,
          workflow_instance_id: type(o.workflow_instance_id, :binary_id),
          tools: o.tools,
          event_id: type(o.event_id, :binary_id),
          hops: o.hops
        }
    )
  end
end
