defmodule Bree.Events.Tasks do
  @moduledoc """
  Tasks' lifecycle as Bree's own events (ADR 0030): `task.started`,
  `task.pull_request_opened` and `task.ended` (its work stopped: idle,
  failed or cancelled), about the task's repository, caused by whoever
  started it.
  """

  alias Bree.{Events, Repo}
  alias Bree.Accounts.Principal
  alias Bree.Git.Repository
  alias Bree.Tasks.Task
  alias Bree.Extensions.Actions.Origins

  def emit(%Task{} = task, type, extra \\ %{}) do
    repo = task.repository_id && Repo.get(Repository, task.repository_id)
    origin = Origins.find(task.org_id, "task", task.id)

    {:ok, event} =
      Events.record(task.org_id, %{
        source: "bree",
        type: type,
        action: nil,
        resources:
          if(repo,
            do: %{
              "repository" => %{
                "id" => repo.external_id,
                "path" => repo.path,
                "bree_id" => repo.id
              }
            },
            else: %{}
          ),
        causation: causation(task, origin),
        payload: Map.merge(Bree.Extensions.Actions.Tasks.view(task), extra)
      })

    # The workflow instance that started the task hears how it goes directly.
    if origin do
      Repo.transact(fn ->
        Bree.Extensions.Router.insert_delivery(
          %{
            id: origin.workflow_instance_id,
            org_id: task.org_id,
            extension_id: origin.extension_id
          },
          %{kind: "task", dedupe: "task:#{event.id}", event_id: event.id, event_seq: event.seq}
        )

        Bree.Extensions.Deliveries.wake_id(task.org_id, origin.workflow_instance_id)
        {:ok, :ok}
      end)
    end

    :ok
  end

  defp causation(%Task{} = task, origin) do
    case origin do
      %{} = origin ->
        %{
          "principal" => %{
            "kind" => "extension",
            "handle" => "ext-" <> origin.extension,
            "member" => true
          },
          "extension" => origin.extension,
          "workflow_instance_id" => origin.workflow_instance_id,
          "task_id" => task.id,
          "event_id" => origin.event_id,
          "hops" => origin.hops
        }

      nil ->
        p = task.requested_by_id && Repo.get(Principal, task.requested_by_id)

        %{
          "principal" =>
            p &&
              %{
                "id" => p.id,
                "kind" => p.kind,
                "handle" => p.handle,
                "member" => p.kind != "extension"
              },
          "task_id" => task.id,
          "hops" => 0
        }
    end
  end
end
