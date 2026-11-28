defmodule Bree.Tools.Environments do
  @moduledoc "Shared checks for a task agent's environment tools (ADR 0022)."

  alias Bree.Repo
  alias Bree.Tools.Context

  @doc "The calling task agent's task."
  def task(%Context{agent: agent}) do
    case Repo.get_by(Bree.Tasks.Task, agent_id: agent.id) do
      nil -> {:error, "you aren't a task's agent"}
      task -> {:ok, task}
    end
  end

  @doc "The task and the person the agent acts for."
  def task_and_principal(%Context{principal: nil}),
    do: {:error, "no one has sent you work, so there is no one to act for"}

  def task_and_principal(%Context{principal: p} = ctx) do
    with {:ok, task} <- task(ctx), do: {:ok, task, p}
  end

  @doc "Paths to carry: relative to /workspace, inside it."
  def carry(args) do
    paths = args["carry"] || []

    cond do
      not is_list(paths) or not Enum.all?(paths, &is_binary/1) ->
        {:error, "carry is a list of paths relative to /workspace"}

      Enum.any?(paths, &outside?/1) ->
        {:error, "carry paths are relative to /workspace and stay inside it"}

      true ->
        {:ok, Enum.map(paths, &String.trim_leading(&1, "/workspace/"))}
    end
  end

  defp outside?(path) do
    path = String.replace_prefix(path, "/workspace/", "")
    path == "" or String.starts_with?(path, "/") or ".." in Path.split(path)
  end
end
