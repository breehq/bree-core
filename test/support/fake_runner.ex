defmodule Bree.FakeRunner do
  @moduledoc """
  An in-memory runner for tests, speaking protocol v1 with a scripted ACP v2
  agent. A prompt is answered with a `messageId`; while idle it starts a run
  that replies `echo: <text>` and goes idle. A prompt containing `hold` keeps
  the run going until another prompt arrives, which steers it and ends it.
  `session/cancel` ends a held run as cancelled. The log streams by `seq`.
  """
  @behaviour Bree.Runner
  use Agent

  def start_link(_ \\ []), do: Agent.start_link(fn -> %{} end, name: __MODULE__)

  def sessions, do: Agent.get(__MODULE__, &Map.get(&1, :sessions, %{}))
  def log({_, actor}), do: Agent.get(__MODULE__, &Map.get(&1, actor, []))
  def git({_, actor}), do: Agent.get(__MODULE__, &get_in(&1, [:git, actor]))

  @doc "The prompts the agent got, in order."
  def prompts(target) do
    for %{"from" => "client", "message" => %{"method" => "session/prompt", "params" => p}} <-
          log(target),
        do: p["prompt"] |> Enum.map_join(&(&1["text"] || &1[:text]))
  end

  @impl true
  def info(_t), do: {:ok, %{"last_seq" => 0}}

  @doc "The next `n` session or message requests fail with 503, like a sandbox the router can't reach."
  def unreachable(n), do: Agent.update(__MODULE__, &Map.put(&1, :unreachable, n))

  @impl true
  def put_session({_, actor}, body) do
    if take_unreachable() do
      {:error, %{status: 503, error: "unavailable", message: "put /v1/session returned 503"}}
    else
      Agent.update(__MODULE__, fn state ->
        Map.update(state, :sessions, %{actor => body}, &Map.put(&1, actor, body))
      end)

      {:ok, %{"harness_state" => "ready", "acp_session_id" => "sess-" <> actor}}
    end
  end

  @impl true
  def put_git({_, actor}, identity) do
    Agent.update(
      __MODULE__,
      &Map.update(&1, :git, %{actor => identity}, fn g -> Map.put(g, actor, identity) end)
    )

    {:ok, %{"git" => identity}}
  end

  @impl true
  def send_acp({_, actor} = t, message) do
    message = Jason.decode!(Jason.encode!(message))

    cond do
      take_unreachable() ->
        {:error, %{status: 503, error: "unavailable", message: "post /v1/acp returned 503"}}

      message["method"] == "session/prompt" ->
        append(actor, [client(message)])
        prompt(t, message)
        {:ok, %{}}

      message["method"] == "session/cancel" ->
        append(actor, [client(message)])

        if held(actor) do
          set_held(actor, nil)

          append(actor, [
            update(%{
              "sessionUpdate" => "state_update",
              "state" => "idle",
              "stopReason" => "cancelled"
            })
          ])
        end

        {:ok, %{}}

      Map.has_key?(message, "result") or Map.has_key?(message, "error") ->
        append(actor, [client(message)])
        answered(actor, message)
        {:ok, %{}}

      true ->
        append(actor, [client(message)])
        {:ok, %{}}
    end
  end

  defp prompt({_, actor}, %{"id" => id, "params" => %{"prompt" => [%{"text" => text}]}}) do
    answer = agent(%{"jsonrpc" => "2.0", "id" => id, "result" => %{"messageId" => "u-#{id}"}})

    case held(actor) do
      nil ->
        running = update(%{"sessionUpdate" => "state_update", "state" => "running"})

        cond do
          String.contains?(text, "hold") ->
            set_held(actor, text)
            append(actor, [answer, running])

          String.contains?(text, "permission") ->
            set_held(actor, text)

            append(actor, [
              answer,
              running,
              agent(%{
                "jsonrpc" => "2.0",
                "id" => "perm-1",
                "method" => "session/request_permission",
                "params" => %{
                  "sessionId" => "s",
                  "title" => "Run tests",
                  "options" => [
                    %{"optionId" => "yes", "name" => "Allow", "kind" => "allow_once"},
                    %{"optionId" => "no", "name" => "Reject", "kind" => "reject_once"}
                  ]
                }
              })
            ])

          true ->
            append(actor, [answer, running, chunk("echo: " <> text), idle()])
        end

      _held ->
        set_held(actor, nil)
        append(actor, [answer, chunk("steered: " <> text), idle()])
    end
  end

  defp answered(actor, %{"id" => "perm-1"} = message) do
    option = get_in(message, ["result", "outcome", "optionId"]) || "none"
    set_held(actor, nil)
    append(actor, [chunk("permission: " <> option), idle()])
  end

  defp answered(_actor, _message), do: :ok

  defp held(actor), do: Agent.get(__MODULE__, &get_in(&1, [:held, actor]))

  defp set_held(actor, value),
    do:
      Agent.update(
        __MODULE__,
        &Map.update(&1, :held, %{actor => value}, fn h -> Map.put(h, actor, value) end)
      )

  defp client(message), do: %{"type" => "acp", "from" => "client", "message" => message}
  defp agent(message), do: %{"type" => "acp", "from" => "agent", "message" => message}

  defp update(u),
    do:
      agent(%{
        "jsonrpc" => "2.0",
        "method" => "session/update",
        "params" => %{"sessionId" => "s", "update" => u}
      })

  defp chunk(text),
    do:
      update(%{
        "sessionUpdate" => "agent_message_chunk",
        "messageId" => "a-#{System.unique_integer([:positive])}",
        "content" => %{"type" => "text", "text" => text}
      })

  defp idle,
    do:
      update(%{"sessionUpdate" => "state_update", "state" => "idle", "stopReason" => "end_turn"})

  defp take_unreachable do
    Agent.get_and_update(__MODULE__, fn state ->
      case Map.get(state, :unreachable, 0) do
        n when n > 0 -> {true, Map.put(state, :unreachable, n - 1)}
        _ -> {false, state}
      end
    end)
  end

  @impl true
  def start_services(_t, services), do: {:ok, %{"services" => Map.keys(services)}}

  @impl true
  def exec(_t, _body), do: {:ok, %{"exit_code" => 0, "output" => "", "seconds" => 0}}

  @impl true
  def stream_log({_, actor}, after_seq, _wait, fun) do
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
end
