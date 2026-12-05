defmodule Bree.BuilderHTTPTest do
  use ExUnit.Case, async: false

  alias Bree.Builder.HTTP

  @moduletag :capture_log

  setup do
    token =
      Path.join(System.tmp_dir!(), "bree-builder-token-#{System.unique_integer([:positive])}")

    File.write!(token, "token")
    builder = Application.get_env(:bree, Bree.Builder)
    kube = Application.get_env(:bree, Bree.Kube)

    Application.put_env(:bree, Bree.Builder,
      url: "http://builder.test",
      req_options: [plug: {Req.Test, __MODULE__}],
      retry_ms: 2_000,
      resume_window_ms: 300,
      reattach_ms: 10
    )

    Application.put_env(:bree, Bree.Kube, Keyword.put(kube, :token_file, token))

    on_exit(fn ->
      Application.put_env(:bree, Bree.Builder, builder)
      Application.put_env(:bree, Bree.Kube, kube)
      File.rm(token)
    end)

    {:ok, calls} = Agent.start_link(fn -> 0 end)
    %{calls: calls}
  end

  defp nth(calls), do: Agent.get_and_update(calls, &{&1 + 1, &1 + 1})

  test "a call the builder refuses while it restarts or drains is made again", %{calls: calls} do
    Req.Test.stub(__MODULE__, fn conn ->
      case nth(calls) do
        1 ->
          Req.Test.transport_error(conn, :econnrefused)

        2 ->
          conn
          |> Plug.Conn.put_status(503)
          |> Req.Test.json(%{error: "unavailable", message: "the builder is shutting down"})

        _ ->
          Req.Test.json(conn, %{environments: %{}})
      end
    end)

    assert {:ok, %{"environments" => %{}}} = HTTP.validate(%{})
    assert Agent.get(calls, & &1) == 3
  end

  test "it gives up within its budget, and at once on another error", %{calls: calls} do
    Req.Test.stub(__MODULE__, fn conn ->
      nth(calls)
      conn |> Plug.Conn.put_status(503) |> Req.Test.json(%{error: "unavailable", message: "no"})
    end)

    assert {:error, %{status: 503}} = HTTP.validate(%{})
    assert Agent.get(calls, & &1) in 2..4

    Agent.update(calls, fn _ -> 0 end)

    Req.Test.stub(__MODULE__, fn conn ->
      nth(calls)
      conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{error: "invalid", message: "no"})
    end)

    assert {:error, %{status: 422}} = HTTP.validate(%{})
    assert Agent.get(calls, & &1) == 1
  end

  test "a build's stream is reattached for as long as the build makes progress", %{calls: calls} do
    # Each attachment yields one more event and drops, for longer in all than
    # the builder may go without an event.
    Req.Test.stub(__MODULE__, fn conn ->
      n = nth(calls)
      Process.sleep(100)
      assert conn.query_params["after"] == to_string(n - 1)

      event =
        if n < 6,
          do: %{event: "step", step: "s#{n}", status: "done", seq: n},
          else: %{event: "built", image: "img", runtime: %{}, seq: n}

      conn
      |> Plug.Conn.put_resp_content_type("application/x-ndjson")
      |> Plug.Conn.send_resp(200, Jason.encode!(event) <> "\n")
    end)

    test = self()

    assert {:ok, %{"event" => "built"}} =
             HTTP.build(Ecto.UUID.generate(), %{}, &send(test, {:event, &1["event"]}))

    assert Agent.get(calls, & &1) == 6
  end

  test "a build that stops making progress is given up", %{calls: calls} do
    Req.Test.stub(__MODULE__, fn conn ->
      nth(calls)
      Process.sleep(100)
      conn |> Plug.Conn.put_status(503) |> Req.Test.json(%{error: "unavailable", message: "no"})
    end)

    assert {:error, %{error: "incomplete"}} =
             HTTP.build(Ecto.UUID.generate(), %{}, fn _ -> :ok end)
  end
end
