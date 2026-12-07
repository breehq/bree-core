defmodule BreeWeb.WebhooksConnectionTest do
  # Over a real server: a refused delivery must not leave its body on a connection that's reused.
  use Bree.DataCase, async: false

  setup do
    server =
      start_supervised!(
        {Bandit, plug: BreeWeb.Webhooks, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    %{port: port}
  end

  defp request(socket, body) do
    :ok =
      :gen_tcp.send(socket, [
        "POST /webhooks/github HTTP/1.1\r\nhost: hooks.test\r\ncontent-type: application/json\r\n",
        "content-length: #{byte_size(body)}\r\n\r\n",
        body
      ])

    recv_response(socket, "")
  end

  defp recv_response(socket, acc) do
    case :binary.split(acc, "\r\n\r\n") do
      [head, _] ->
        head

      _ ->
        {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
        recv_response(socket, acc <> data)
    end
  end

  test "a refused large delivery closes its connection, and the next one is answered", %{
    port: port
  } do
    body = ~s({"x":") <> String.duplicate("a", 30_000) <> ~s("})
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

    head = request(socket, body)
    assert head =~ ~r/^HTTP\/1.1 (401|503)/
    assert head =~ ~r/connection: close/i
    assert {:error, :closed} = :gen_tcp.recv(socket, 0, 5_000)

    {:ok, again} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    assert request(again, body) =~ ~r/^HTTP\/1.1 (401|503)/
  end

  test "unknown paths close their connection too", %{port: port} do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])

    :ok =
      :gen_tcp.send(
        socket,
        "POST /elsewhere HTTP/1.1\r\nhost: hooks.test\r\ncontent-length: 5\r\n\r\nhello"
      )

    head = recv_response(socket, "")
    assert head =~ "HTTP/1.1 404"
    assert head =~ ~r/connection: close/i
  end
end
