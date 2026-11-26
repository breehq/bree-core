defmodule Bree.Runtimes.Provisioner do
  @moduledoc """
  Brings one organization's runtime up to the current spec: creates its
  atespace, creates the template, and waits for the template's golden snapshot.
  One per organization at a time; it stops when done.
  """
  use GenServer, restart: :temporary
  require Logger
  alias Bree.{Audit, Repo, Runtimes, Substrate}

  @registry Bree.Runtimes.Registry
  @deadline_ms 15 * 60_000

  def start(org) do
    case DynamicSupervisor.start_child(Bree.Runtimes.Supervisor, {__MODULE__, org}) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      other -> other
    end
  end

  def start_link(org),
    do: GenServer.start_link(__MODULE__, org, name: {:via, Registry, {@registry, org.id}})

  @impl true
  def init(org) do
    Repo.put_org(org.id)
    {:ok, %{org: org, spec: nil, deadline: nil}, {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, %{org: org} = state) do
    with {:ok, spec} <- Runtimes.Spec.current(),
         {:ok, :ok} <- Substrate.create_atespace(org.atespace),
         {:ok, :ok} <- Substrate.create_actor_template(org.atespace, spec.name, spec.template) do
      send(self(), :poll)

      {:noreply,
       %{state | spec: spec, deadline: System.monotonic_time(:millisecond) + @deadline_ms}}
    else
      {:error, e} -> fail(state, message(e))
    end
  end

  @impl true
  def handle_info(:poll, %{org: org, spec: spec} = state) do
    case Substrate.get_actor_template(org.atespace, spec.name) do
      {:ok, %{golden_tag: tag}} when is_binary(tag) ->
        Runtimes.mark_ready(org.id, spec.name, spec.digest)
        Audit.record!(org.id, "runtime.ready", data: %{template: spec.name})
        {:stop, :normal, state}

      {:ok, %{error: error}} when is_binary(error) ->
        fail(state, "the sandbox template failed to build: #{error}")

      result ->
        if System.monotonic_time(:millisecond) > state.deadline do
          fail(
            state,
            "the sandbox template wasn't ready after #{div(@deadline_ms, 60_000)} minutes"
          )
        else
          with {:error, e} <- result,
               do: Logger.warning("checking #{org.atespace}/#{spec.name}: #{message(e)}")

          Process.send_after(self(), :poll, poll_ms())
          {:noreply, state}
        end
    end
  end

  defp fail(%{org: org} = state, error) do
    Logger.error("runtime for #{org.slug}: #{error}")
    Runtimes.mark_failed(org.id, error)
    Audit.record!(org.id, "runtime.failed", outcome: "error", data: %{error: error})
    {:stop, :normal, state}
  end

  defp poll_ms, do: Application.get_env(:bree, Bree.Runtimes)[:poll_ms] || 3_000

  defp message(e) when is_binary(e), do: e
  defp message(%{message: m}), do: m
  defp message(e), do: inspect(e)
end
