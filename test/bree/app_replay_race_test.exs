defmodule Bree.AppReplayRaceTest do
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias Bree.{Repo, TestApp}
  alias Bree.Apps.Tokens
  alias Ecto.Adapters.SQL.Sandbox

  defp unboxed(fun), do: Sandbox.unboxed_run(Bree.Repo.Postgres, fun)

  setup do
    Mox.set_mox_global()
    TestApp.quiet_agents()

    on_exit(fn ->
      TestApp.stop_agents()

      unboxed(fn ->
        Repo.system(fn -> Repo.query!("TRUNCATE organizations, users, apps CASCADE") end)
      end)
    end)
  end

  test "of the same jti on separate connections at once, one is accepted" do
    {org, app, key} =
      unboxed(fn ->
        org = TestApp.org!()
        key = TestApp.key()
        {org, TestApp.register!(org.owner, key), key}
      end)

    for round <- 1..5 do
      token = TestApp.assertion(app, org.org, key, %{"sub" => "u#{round}"})

      results =
        1..6
        |> Task.async_stream(
          fn _ -> unboxed(fn -> Tokens.exchange(token, TestApp.audience()) end) end,
          max_concurrency: 6,
          timeout: 30_000
        )
        |> Enum.map(fn {:ok, r} -> r end)

      assert [{:ok, _}] = Enum.filter(results, &match?({:ok, _}, &1))
      assert Enum.count(results, &(&1 == {:error, :replayed})) == 5
    end
  end
end
