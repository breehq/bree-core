defmodule Bree.FakeRunner do
  @moduledoc """
  An in-memory runner for tests: a turn appends `turn_started`, the agent's reply
  (`echo: <prompt>`) and `turn_completed` to the actor's event log; events stream
  by `seq` like the real protocol.
  """
  @behaviour Bree.Runner
  use Agent

  def start_link(_ \\ []), do: Agent.start_link(fn -> %{} end, name: __MODULE__)

  def sessions, do: Agent.get(__MODULE__, &Map.get(&1, :sessions, %{}))
  def log({_, actor}), do: Agent.get(__MODULE__, &Map.get(&1, actor, []))

  @impl true
  def info(_t), do: {:ok, %{"last_seq" => 0}}

  @doc "The next `n` session or turn requests fail with 503, like a sandbox the router can't reach."
  def unreachable(n), do: Agent.update(__MODULE__, &Map.put(&1, :unreachable, n))

  @impl true
  def put_session({_, actor}, body) do
    Agent.get_and_update(__MODULE__, fn state ->
      case Map.get(state, :unreachable, 0) do
        n when n > 0 ->
          {:unreachable, Map.put(state, :unreachable, n - 1)}

        _ ->
          {:ok, Map.update(state, :sessions, %{actor => body}, &Map.put(&1, actor, body))}
      end
    end)
    |> case do
      :unreachable ->
        {:error, %{status: 503, error: "unavailable", message: "put /v0/session returned 503"}}

      :ok ->
        {:ok, %{"harness_state" => "ready"}}
    end
  end

  @impl true
  def start_turn(target, body) do
    if take_unreachable(),
      do: {:error, %{status: 503, error: "unavailable", message: "post /v0/turns returned 503"}},
      else: run_turn(target, body)
  end

  defp take_unreachable do
    Agent.get_and_update(__MODULE__, fn state ->
      case Map.get(state, :unreachable, 0) do
        n when n > 0 -> {true, Map.put(state, :unreachable, n - 1)}
        _ -> {false, state}
      end
    end)
  end

  defp run_turn({_, actor}, %{turn_id: id, prompt: [%{text: text}]} = body) do
    reply = "echo: " <> text

    append(actor, [
      %{"type" => "turn_started", "turn_id" => id, "principal" => stringify(body.principal)},
      %{
        "type" => "acp_update",
        "turn_id" => id,
        "acp" => %{
          "update" => %{
            "sessionUpdate" => "agent_message_chunk",
            "content" => %{"type" => "text", "text" => reply}
          }
        }
      },
      %{"type" => "turn_completed", "turn_id" => id, "stop_reason" => "end_turn"}
    ])

    {:ok, %{"turn_id" => id, "state" => "running"}}
  end

  @impl true
  def cancel_turn(_t, id), do: {:ok, %{"turn_id" => id}}

  @impl true
  def start_services(_t, services), do: {:ok, %{"services" => Map.keys(services)}}

  @impl true
  def exec(_t, _body), do: {:ok, %{"exit_code" => 0, "output" => "", "seconds" => 0}}

  @impl true
  def answer_permission(_t, id, option), do: {:ok, %{"request_id" => id, "outcome" => option}}

  @impl true
  def stream_events({_, actor}, after_seq, _wait, fun) do
    for e <- Agent.get(__MODULE__, &Map.get(&1, actor, [])), e["seq"] > after_seq, do: fun.(e)
    Process.sleep(10)
    :ok
  end

  defp append(actor, events) do
    Agent.update(__MODULE__, fn state ->
      log = Map.get(state, actor, [])

      new =
        events
        |> Enum.with_index(length(log) + 1)
        |> Enum.map(fn {e, seq} -> Map.put(e, "seq", seq) end)

      Map.put(state, actor, log ++ new)
    end)
  end

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)
end
