defmodule Bree.GitProviders.GitHubRedeliverTest do
  use Bree.DataCase, async: false

  alias Bree.Fixtures
  alias Bree.GitProviders.GitHub.App

  setup do
    Fixtures.github_app!()
    pem = JOSE.JWK.generate_key({:rsa, 2048}) |> JOSE.JWK.to_pem() |> elem(1)
    :ok = Bree.InstanceSecrets.put("git.github.github.com.private_key", pem, nil)
    :ok
  end

  test "deliveries Bree refused are redelivered; the rest are left alone" do
    test = self()

    Req.Test.stub(App, fn conn ->
      assert ["Bearer " <> _] = Plug.Conn.get_req_header(conn, "authorization")

      case {conn.method, conn.request_path} do
        {"GET", "/app/hook/deliveries"} ->
          Req.Test.json(conn, [
            %{id: 1, guid: "g1", event: "ping", status_code: 503, redelivery: false},
            %{id: 2, guid: "g2", event: "push", status_code: 202, redelivery: false},
            %{id: 3, guid: "g3", event: "ping", status_code: 503, redelivery: true}
          ])

        {"POST", "/app/hook/deliveries/" <> id} ->
          send(test, {:redelivered, id})
          conn |> Plug.Conn.put_status(202) |> Req.Test.json(%{})
      end
    end)

    assert {:ok, 1} = App.redeliver_failed()
    assert_received {:redelivered, "1/attempts"}
    refute_received {:redelivered, _}
  end
end
