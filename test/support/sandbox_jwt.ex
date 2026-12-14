defmodule Bree.SandboxJWT do
  @moduledoc "Signs sandboxes' actor JWTs for tests with the key whose public half is in config/test.exs."

  @test_key %{
    "kty" => "EC",
    "crv" => "P-256",
    "d" => "oDaQRV30dweTrHKl0umtYveXN4tMK7gMySIUqCenSP0",
    "x" => "ok-zKLnLRRtgFXzpEwP1aBi8GspdCToHaBJLGoPoyeY",
    "y" => "CdURBhnYN43tpE6OtMeij9y8ZZyiJqkdQ5ajMNjmFzU"
  }

  def key, do: JOSE.JWK.from_map(@test_key)

  def claims(atespace, sandbox, overrides \\ %{}) do
    now = System.system_time(:second)

    Map.merge(
      %{
        "iss" => "https://idp.ate-system.svc",
        "sub" => "actor/#{atespace}/#{sandbox}",
        "aud" => ["bree-core"],
        "iat" => now,
        "nbf" => now - 300,
        "exp" => now + 600,
        "jti" => "test",
        "actor.ate.dev" => %{
          "atespace" => atespace,
          "actorName" => sandbox,
          "actorUID" => "00000000-0000-0000-0000-000000000001"
        }
      },
      overrides
    )
  end

  def sign(claims, opts \\ []) do
    jwk = Keyword.get(opts, :key, key())
    header = %{"alg" => "ES256", "typ" => "JWT", "kid" => Keyword.get(opts, :kid, "test-key")}
    {_, token} = jwk |> JOSE.JWT.sign(header, claims) |> JOSE.JWS.compact()
    token
  end

  def token(atespace, sandbox, overrides \\ %{}),
    do: atespace |> claims(sandbox, overrides) |> sign()
end
