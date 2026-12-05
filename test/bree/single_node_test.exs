defmodule Bree.SingleNodeTest do
  use ExUnit.Case, async: true

  alias Bree.SingleNode

  test "the running core holds the lock" do
    {:ok, conn} = SingleNode.connect()
    refute SingleNode.try_lock(conn)
  end

  test "one session holds a lock until its connection is gone" do
    name = "test.#{System.unique_integer([:positive])}"
    Process.flag(:trap_exit, true)
    {:ok, first} = SingleNode.connect()
    {:ok, second} = SingleNode.connect()

    assert SingleNode.try_lock(first, name)
    refute SingleNode.try_lock(second, name)

    GenServer.stop(first)
    assert eventually(fn -> SingleNode.try_lock(second, name) end)
  end

  # Postgres releases a session's locks once its backend has exited.
  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(20) && eventually(fun, tries - 1)
    end
  end
end
