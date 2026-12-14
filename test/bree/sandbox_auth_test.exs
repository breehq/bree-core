defmodule Bree.SandboxAuthTest do
  use ExUnit.Case, async: true

  alias Bree.SandboxAuth
  alias Bree.SandboxJWT

  defp verify(overrides, opts \\ []),
    do:
      "team-a"
      |> SandboxJWT.claims("agent-1", overrides)
      |> SandboxJWT.sign(opts)
      |> SandboxAuth.verify()

  test "accepts a valid sandbox token" do
    assert {:ok, %{atespace: "team-a", sandbox: "agent-1", actor_uid: uid, claims: claims}} =
             verify(%{})

    assert uid == "00000000-0000-0000-0000-000000000001"
    assert claims["sub"] == "actor/team-a/agent-1"
  end

  test "accepts an audience among several" do
    assert {:ok, _} = verify(%{"aud" => ["other", "bree-core"]})
  end

  test "rejects a wrong audience" do
    assert verify(%{"aud" => ["other"]}) == {:error, :bad_audience}
    assert verify(%{"aud" => "bree-core"}) == {:error, :bad_audience}
  end

  test "rejects an expired token" do
    assert verify(%{"exp" => System.system_time(:second) - 1}) == {:error, :expired}
  end

  test "rejects a token not yet valid" do
    assert verify(%{"nbf" => System.system_time(:second) + 60}) == {:error, :not_yet_valid}
  end

  test "rejects a wrong issuer" do
    assert verify(%{"iss" => "https://idp.example.com"}) == {:error, :bad_issuer}
  end

  test "rejects a worker-for-actor token" do
    assert verify(%{"sub" => "worker-for-actor/team-a/agent-1"}) == {:error, :not_actor}
  end

  test "rejects a sub that disagrees with the actor.ate.dev claim" do
    assert verify(%{"sub" => "actor/team-b/agent-1"}) == {:error, :bad_actor_claim}
  end

  test "rejects a bad signature" do
    other = JOSE.JWK.generate_key({:ec, "P-256"})
    assert verify(%{}, key: other) == {:error, :bad_signature}
  end

  test "rejects an unknown kid" do
    other = JOSE.JWK.generate_key({:ec, "P-256"})
    assert verify(%{}, key: other, kid: "unknown") == {:error, :unknown_kid}
  end

  test "rejects garbage and unsupported algorithms" do
    assert SandboxAuth.verify("not-a-jwt") == {:error, :malformed}

    {_, hs} =
      JOSE.JWK.from_oct("secret")
      |> JOSE.JWT.sign(%{"alg" => "HS256", "kid" => "test-key"}, SandboxJWT.claims("a", "b"))
      |> JOSE.JWS.compact()

    assert SandboxAuth.verify(hs) == {:error, :unsupported_alg}
  end

  describe "fetching the key set" do
    setup do
      issuer = "https://idp.ate-system.svc"
      kid = "fetched"
      jwk = JOSE.JWK.generate_key({:ec, "P-256"})
      {_, public} = JOSE.JWK.to_public_map(jwk)
      test = self()
      name = :"sandbox_auth_#{System.unique_integer([:positive])}"

      Req.Test.stub(name, fn conn ->
        send(test, {:fetched, conn.host, conn.port, conn.request_path})

        case conn.request_path do
          "/.well-known/openid-configuration" ->
            Req.Test.json(conn, %{"issuer" => issuer, "jwks_uri" => issuer <> "/openid/v1/jwks"})

          "/openid/v1/jwks" ->
            Req.Test.json(conn, %{
              "keys" => [Map.merge(public, %{"kid" => kid, "alg" => "ES256", "use" => "sig"})]
            })
        end
      end)

      config = [
        issuer: issuer,
        audience: "bree-core",
        jwks_connect_url: "https://localhost:18445",
        req_options: [plug: {Req.Test, name}]
      ]

      pid = start_supervised!({SandboxAuth, name: name, config: config})
      Req.Test.allow(name, self(), pid)
      %{name: name, jwk: jwk, kid: kid}
    end

    test "fetches on an unknown kid through the connect URL, then rate-limits", ctx do
      token =
        "team-a" |> SandboxJWT.claims("agent-1") |> SandboxJWT.sign(key: ctx.jwk, kid: ctx.kid)

      assert {:ok, %{sandbox: "agent-1"}} = SandboxAuth.verify(token, ctx.name)
      assert_received {:fetched, "localhost", 18445, "/.well-known/openid-configuration"}
      assert_received {:fetched, "localhost", 18445, "/openid/v1/jwks"}

      assert {:ok, _} = SandboxAuth.verify(token, ctx.name)
      refute_received {:fetched, _, _, _}

      stranger = "team-a" |> SandboxJWT.claims("agent-1") |> SandboxJWT.sign(kid: "stranger")
      assert SandboxAuth.verify(stranger, ctx.name) == {:error, :unknown_kid}
      refute_received {:fetched, _, _, _}
    end
  end
end
