defmodule Bree.Owning do
  @moduledoc """
  Runs what this node owns through its instance (ADR 0028), apart from what
  serves requests: the instance, and under it the coordinators it claims.
  When the instance stops, or the database can't be reached, only this stops,
  and it's started again, as a new incarnation, until it stays up.

  Before anything is owned, or a request is served, Postgres must be seen to
  enforce organization isolation (`Bree.Repo.Guard`). A database that can't
  answer is asked again; one that answers wrongly stops the core.
  """
  use GenServer
  require Logger

  @doc "Whether the database has been seen to enforce organization isolation."
  def verified?, do: :persistent_term.get(__MODULE__, false)

  def start_link(children), do: GenServer.start_link(__MODULE__, children, name: __MODULE__)

  def child_spec(children) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [children]},
      type: :supervisor,
      shutdown: :infinity
    }
  end

  @impl true
  def init(children) do
    Process.flag(:trap_exit, true)
    send(self(), :start)
    {:ok, %{children: children, supervisor: nil, waiting: nil}}
  end

  @impl true
  def handle_info(:start, %{supervisor: nil} = state) do
    with :ok <- verify(),
         {:ok, pid} <- Supervisor.start_link(state.children, strategy: :rest_for_one) do
      if state.waiting, do: Logger.info("this node owns again")
      {:noreply, %{state | supervisor: pid, waiting: nil}}
    else
      {:error, reason} -> {:noreply, again(state, reason)}
    end
  end

  def handle_info({:EXIT, pid, reason}, %{supervisor: pid} = state),
    do: {:noreply, again(%{state | supervisor: nil}, reason)}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{supervisor: pid}) when is_pid(pid),
    do: Supervisor.stop(pid, :shutdown, :infinity)

  def terminate(_reason, _state), do: :ok

  defp verify do
    if verified?() do
      :ok
    else
      Bree.Repo.Guard.check!()
      Bree.Repo.Replication.check()
      :persistent_term.put(__MODULE__, true)
    end
  rescue
    e -> if Bree.Repo.unavailable?(e), do: {:error, e}, else: reraise(e, __STACKTRACE__)
  end

  defp again(state, reason) do
    unless state.waiting,
      do: Logger.error("this node owns nothing until it can start again: #{describe(reason)}")

    Process.send_after(self(), :start, config(:retry_ms))
    %{state | waiting: true}
  end

  defp describe(reason) when is_exception(reason), do: Exception.message(reason)
  defp describe(reason), do: inspect(reason)

  defp config(key) do
    defaults = [retry_ms: 1_000]
    Keyword.get(Application.get_env(:bree, __MODULE__, []), key, defaults[key])
  end
end
