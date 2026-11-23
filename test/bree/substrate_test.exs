defmodule Bree.SubstrateTest do
  use ExUnit.Case, async: true

  import Mox

  alias Bree.Substrate
  alias Bree.Substrate.{Actor, Error}

  setup :verify_on_exit!

  test "dispatches to the configured implementation" do
    actor = %Actor{atespace: "bree-dev", name: "a1", state: :suspended}

    expect(Bree.SubstrateMock, :create_actor, fn "bree-dev", "a1", "tmpl" -> {:ok, actor} end)
    expect(Bree.SubstrateMock, :suspend_actor, fn "bree-dev", "a1", :sync -> {:ok, actor} end)

    expect(Bree.SubstrateMock, :get_actor, fn "bree-dev", "a1" ->
      {:error, Error.new(:not_found, "actor not found")}
    end)

    assert {:ok, ^actor} = Substrate.create_actor("bree-dev", "a1", "tmpl")
    assert {:ok, ^actor} = Substrate.suspend_actor("bree-dev", "a1", :sync)
    assert {:error, %Error{code: :not_found}} = Substrate.get_actor("bree-dev", "a1")
  end

  test "rejects an unknown suspend mode" do
    assert_raise FunctionClauseError, fn -> Substrate.suspend_actor("bree-dev", "a1", :later) end
  end
end
