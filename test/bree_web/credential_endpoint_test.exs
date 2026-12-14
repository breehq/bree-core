defmodule BreeWeb.CredentialEndpointTest do
  use BreeWeb.ConnCase, async: true

  import Mox
  alias Bree.{Agents, Models, Repo, Scope}

  setup :verify_on_exit!

  setup do
    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "bree-acme"})

    agent =
      Repo.with_org(org.id, fn ->
        {:ok, p} = Bree.Fixtures.create_principal(org, %{kind: "human", handle: "o", name: "O"})
        p = p |> Ecto.Changeset.change(role: "owner") |> Repo.update!()
        {:ok, _} = Bree.Secrets.set(Scope.new(org, p), "anthropic", "sk-ant-oat01-live", nil)
        conv = Repo.insert!(%Bree.Conversations.Conversation{org_id: org.id, created_by_id: p.id})
        Agents.create_agent!(org, conv.id, "front")
      end)

    body = %{
      uri: Models.credential_uri(org.id, "anthropic"),
      actor_spiffe_id: "spiffe://substrate-actor.local/actor/bree-acme/#{agent.sandbox_name}"
    }

    %{body: body}
  end

  defp call(token, body) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> token)
    |> post("/internal/v0/credentials", body)
  end

  test "bree-egress gets the credential", %{body: body} do
    expect(Bree.TokenReviewMock, :review, fn "sa-token", "bree-core" ->
      {:ok, "system:serviceaccount:bree-system:bree-egress"}
    end)

    conn = call("sa-token", body)
    assert json_response(conn, 200)["secret"] == Base.encode64("sk-ant-oat01-live")
    assert get_resp_header(conn, "cache-control") == ["no-store"]
  end

  @tag :capture_log
  test "any other caller is refused", %{body: body} do
    expect(Bree.TokenReviewMock, :review, fn _, _ ->
      {:ok, "system:serviceaccount:default:default"}
    end)

    assert call("other", body) |> json_response(401)

    expect(Bree.TokenReviewMock, :review, fn _, _ -> {:error, "token rejected"} end)
    assert call("forged", body) |> json_response(401)

    assert build_conn() |> post("/internal/v0/credentials", body) |> json_response(401)
  end
end
