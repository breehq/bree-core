defmodule Bree.Runtimes.Provisioner do
  @moduledoc """
  Builds the template for one target: an organization's front runtime or one
  of its environments (ADRs 0012, 0014). It makes sure the organization's
  atespace exists, creates the template for the current spec (shared by every
  target with the same spec), waits for its golden snapshot, and reports to the
  target's owner (`mark_ready/4`, `mark_failed/3`). One per target at a time.
  """
  use GenServer
  require Logger
  alias Bree.{Audit, Repo, Runtimes, Substrate}

  @registry Bree.Runtimes.Registry
  @deadline_ms 15 * 60_000

  @type target :: %{
          org: Bree.Accounts.Organization.t(),
          owner: module,
          id: Ecto.UUID.t(),
          label: String.t()
        }

  @spec start(target) :: {:ok, pid} | {:error, term}
  def start(target) do
    case DynamicSupervisor.start_child(Bree.Runtimes.Supervisor, {__MODULE__, target}) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      other -> other
    end
  end

  def child_spec(target),
    do: %{
      id: {__MODULE__, target.id},
      start: {__MODULE__, :start_link, [target]},
      restart: :temporary
    }

  def start_link(target),
    do:
      GenServer.start_link(__MODULE__, target,
        name: {:via, Registry, {@registry, {target.owner, target.id}}}
      )

  @impl true
  def init(target) do
    Repo.put_org(target.org.id)
    {:ok, %{target: target, org: target.org, spec: nil, deadline: nil}, {:continue, :start}}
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
        %{owner: owner, id: id, label: label} = state.target
        owner.mark_ready(org.id, id, spec.name, spec.digest)
        Audit.record!(org.id, "template.ready", data: %{template: spec.name, for: label})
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

  defp fail(%{org: org, target: %{owner: owner, id: id, label: label}} = state, error) do
    Logger.error("#{label} of #{org.slug}: #{error}")
    owner.mark_failed(org.id, id, error)
    Audit.record!(org.id, "template.failed", outcome: "error", data: %{error: error, for: label})
    {:stop, :normal, state}
  end

  defp poll_ms, do: Application.get_env(:bree, Bree.Runtimes)[:poll_ms] || 3_000

  defp message(e) when is_binary(e), do: e
  defp message(%{message: m}), do: m
  defp message(e), do: inspect(e)
end
