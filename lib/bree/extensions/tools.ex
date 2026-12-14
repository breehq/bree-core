defmodule Bree.Extensions.Tools do
  @moduledoc """
  Extensions' provenance-scoped tools (ADR 0030): offered only to agents an
  extension started (its tasks and short-lived agents), namespaced
  `<extension>__<tool>`, and handled by the workflow instance that started the agent, in
  a call lane beside its queue: the call waits for the workflow instance's lease, runs
  against its state, may change it, and returns its result or error to the
  agent. A tool call isn't retried.
  """

  require Logger
  import Ecto.Query
  alias Bree.Repo
  alias Bree.Tools.Context
  alias Bree.Extensions.{WorkflowInstance, Deliveries, Extension, Version, Worker}
  alias Bree.Extensions.Actions.Origins

  @deadline_ms 30_000
  @poll_ms 100

  @doc "The extension tools offered to the calling agent, as tool maps."
  def for(%Context{agent: agent}) do
    case origin(agent) do
      nil ->
        []

      %{tools: []} ->
        []

      origin ->
        with %Extension{status: "active", active_version_id: vid} = ext when vid != nil <-
               Repo.get(Extension, origin.extension_id),
             %Version{} = version <- Repo.get(Version, vid) do
          for tool <- version.manifest["tools"], tool["name"] in origin.tools do
            %{
              name: ext.name <> "__" <> tool["name"],
              description: "[#{ext.name} extension] " <> tool["description"],
              input_schema: tool["input_schema"],
              call: fn ctx, args -> call(ctx, origin, ext, tool, args) end
            }
          end
        else
          _ -> []
        end
    end
  end

  defp origin(%{kind: "task", id: agent_id, org_id: org_id}) do
    case Repo.get_by(Bree.Tasks.Task, agent_id: agent_id) do
      nil -> nil
      task -> Origins.find(org_id, "task", task.id)
    end
  end

  defp origin(%{kind: "run", id: agent_id, org_id: org_id}),
    do: Origins.find(org_id, "agent", agent_id)

  defp origin(_), do: nil

  defp call(ctx, origin, ext, tool, args) do
    with :ok <- Bree.JSONSchema.validate(tool["input_schema"], args),
         {:ok, lease} <-
           lease(
             origin.workflow_instance_id,
             origin.hops,
             System.monotonic_time(:millisecond) + @deadline_ms
           ) do
      try do
        version = Repo.get!(Version, ext.active_version_id)
        instance = Repo.get!(WorkflowInstance, origin.workflow_instance_id)

        body = %{
          "protocol" => Bree.Extensions.Manifest.protocol(),
          "api" => Deliveries.api_url(version),
          "call" => %{
            "id" => lease.call_id,
            "token" => Base.url_encode64(lease.token, padding: false),
            "deadline_ms" => @deadline_ms
          },
          "extension" => %{"id" => ext.id, "name" => ext.name, "version" => version.digest},
          "tool" => tool["name"],
          "arguments" => args,
          "caller" => caller(ctx),
          "workflow_instance" => Deliveries.instance_map(instance, version)
        }

        case Worker.tool(version, body, @deadline_ms) do
          {:ok, %{"error" => e}} when is_binary(e) ->
            {:error, e}

          {:ok, %{} = answer} ->
            with :ok <- keep_state(lease, answer, version) do
              case answer["result"] do
                r when is_binary(r) or is_map(r) -> {:ok, r}
                nil -> {:ok, "done"}
                r -> {:ok, Jason.encode!(r)}
              end
            end

          {:error, message} ->
            Logger.warning("extension tool #{ext.name}__#{tool["name"]} failed: #{message}",
              org_id: ext.org_id,
              extension: ext.name
            )

            {:error, "the #{ext.name} extension couldn't handle the call: #{message}"}
        end
      after
        release(lease)
      end
    end
  end

  defp caller(%Context{agent: agent}) do
    task = agent.kind == "task" && Repo.get_by(Bree.Tasks.Task, agent_id: agent.id)
    %{"agent_id" => agent.id, "kind" => agent.kind, "task_id" => task && task.id}
  end

  # Takes the workflow instance's lease for a call, waiting for a delivery in progress up to the deadline.
  defp lease(workflow_instance_id, hops, deadline) do
    now = Bree.Clock.now()
    token = :crypto.strong_rand_bytes(32)
    call_id = UUIDv7.generate()

    {n, instances} =
      Repo.update_all(
        from(a in WorkflowInstance,
          where:
            a.id == ^workflow_instance_id and a.status == "active" and
              (is_nil(a.lease_expires_at) or a.lease_expires_at < ^now),
          select: a
        ),
        inc: [lease_attempt: 1],
        set: [
          lease_token_hash: Deliveries.hash(token),
          lease_expires_at: DateTime.add(now, @deadline_ms + 5_000, :millisecond),
          lease_delivery_id: call_id,
          lease_hops: hops
        ]
      )

    cond do
      n == 1 ->
        {:ok,
         %{
           workflow_instance_id: workflow_instance_id,
           attempt: hd(instances).lease_attempt,
           token: token,
           call_id: call_id
         }}

      System.monotonic_time(:millisecond) > deadline ->
        {:error, "the workflow is busy; try again shortly"}

      not Repo.exists?(
        from a in WorkflowInstance, where: a.id == ^workflow_instance_id and a.status == "active"
      ) ->
        {:error, "the workflow that offered this tool has ended"}

      true ->
        Process.sleep(@poll_ms)
        lease(workflow_instance_id, hops, deadline)
    end
  end

  defp keep_state(lease, %{"state" => %{} = state} = answer, version) do
    bytes = byte_size(Jason.encode!(state))

    if bytes > 262_144,
      do: {:error, "the tool's state is larger than 262144 bytes; it was discarded"},
      else: store_state(lease, state, bytes, answer, version)
  end

  defp keep_state(_lease, _answer, _version), do: :ok

  defp store_state(lease, state, bytes, answer, version) do
    {n, _} =
      Repo.update_all(
        from(a in WorkflowInstance,
          where: a.id == ^lease.workflow_instance_id and a.lease_attempt == ^lease.attempt
        ),
        set: [
          state: state,
          state_bytes: bytes,
          state_version: answer["state_version"] || version.manifest["state_version"],
          written_by_id: version.id,
          updated_at: DateTime.utc_now()
        ]
      )

    if n == 1, do: :ok, else: {:error, "the call took too long; its result was discarded"}
  end

  defp release(lease) do
    Repo.update_all(
      from(a in WorkflowInstance,
        where: a.id == ^lease.workflow_instance_id and a.lease_attempt == ^lease.attempt
      ),
      set: [lease_expires_at: nil, lease_token_hash: nil, lease_delivery_id: nil]
    )

    Deliveries.wake_id(
      Repo.get!(WorkflowInstance, lease.workflow_instance_id).org_id,
      lease.workflow_instance_id
    )
  end
end
