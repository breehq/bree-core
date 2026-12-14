defmodule Bree.ActivityTest do
  use Bree.DataCase, async: false

  alias Bree.Activity
  alias Bree.Agents.Agent

  @org "01a00000-0000-7000-8000-000000000001"

  setup do
    Phoenix.PubSub.subscribe(Bree.PubSub, Activity.topic(@org))
    Process.delete(:activity_seen)
    %{agent: %Agent{id: Ecto.UUID.generate(), org_id: @org, sandbox_name: "t-1", kind: "task"}}
  end

  defp entry(update), do: %{"message" => %{"params" => %{"update" => update}}}

  test "a tool call is published once by its title, and never as a bare \"Terminal\"", %{agent: a} do
    call = %{"sessionUpdate" => "tool_call_update", "toolCallId" => "c1"}

    Activity.agent_entry(a, entry(Map.put(call, "title", "Terminal")), nil)
    refute_receive {:activity, _}, 50

    Activity.agent_entry(a, entry(Map.put(call, "title", "ls -la")), nil)
    Activity.agent_entry(a, entry(Map.put(call, "title", "ls -la")), nil)
    assert_receive {:activity, %{kind: "agent.tool", title: "ls -la", tool: nil}}
    refute_receive {:activity, _}, 50

    Activity.agent_entry(
      a,
      entry(%{call | "toolCallId" => "c2"} |> Map.put("title", "bree: start_task")),
      nil
    )

    assert_receive {:activity, %{kind: "agent.tool", tool: "bree:start_task"}}
  end

  test "writing is published once per run", %{agent: a} do
    chunk = entry(%{"sessionUpdate" => "agent_message_chunk"})
    Activity.agent_entry(a, chunk, "r1")
    Activity.agent_entry(a, chunk, "r1")
    assert_receive {:activity, %{kind: "agent.writing"}}
    refute_receive {:activity, _}, 50
    Activity.agent_entry(a, chunk, "r2")
    assert_receive {:activity, %{kind: "agent.writing"}}
  end
end
