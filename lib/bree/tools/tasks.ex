defmodule Bree.Tools.Tasks do
  @moduledoc "Shared checks for the front agent's task tools."

  alias Bree.Tasks
  alias Bree.Tools.Context

  @doc "Task tools act for the person the agent acts for: the sender of its latest message."
  def principal(%Context{principal: nil}),
    do: {:error, "no one has sent you work, so there is no one to act for"}

  def principal(%Context{principal: p}), do: {:ok, p}

  @doc "A task that person can see from the calling front agent's conversation."
  def fetch(%Context{agent: agent, org: org} = ctx, id) do
    with {:ok, principal} <- principal(ctx),
         {:ok, task} <- Tasks.get(org.id, id),
         true <- Tasks.visible?(task, principal, agent.conversation_id) do
      {:ok, task}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      _ -> {:error, "no task #{id} that you can see"}
    end
  end

  def errors(%Ecto.Changeset{} = cs), do: cs |> BreeWeb.Api.JSON.errors() |> inspect()
  def errors(other), do: inspect(other)
end
