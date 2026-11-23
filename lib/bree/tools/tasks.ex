defmodule Bree.Tools.Tasks do
  @moduledoc "Shared checks for the front agent's task tools."

  alias Bree.Tasks
  alias Bree.Tools.Context

  def front?(agent), do: agent.kind == "front"

  @doc "The turn's principal: task tools act for the person whose turn is running."
  def principal(%Context{principal: nil}),
    do: {:error, "no turn is running, so there is no one to act for"}

  def principal(%Context{principal: p}), do: {:ok, p}

  @doc "A task in the calling front agent's conversation."
  def fetch(%Context{agent: agent, org: org}, id) do
    case Tasks.get(org.id, id) do
      {:ok, %{conversation_id: c} = task} when c == agent.conversation_id -> {:ok, task}
      _ -> {:error, "no task #{id} in this conversation"}
    end
  end

  def errors(%Ecto.Changeset{} = cs), do: cs |> BreeWeb.Api.JSON.errors() |> inspect()
  def errors(other), do: inspect(other)
end
