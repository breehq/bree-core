defmodule Bree.TestApp do
  @moduledoc false

  alias Bree.{Apps, Repo, Scope}
  alias Bree.Apps.Tokens

  @audience "http://bree.test"

  def audience, do: @audience

  def quiet_agents do
    Mox.stub(Bree.SubstrateMock, :create_actor, fn _, name, _ -> {:ok, %{name: name}} end)
    Mox.stub(Bree.SubstrateMock, :put_egress_policy, fn _, _, _ -> {:ok, %{}} end)
    Mox.stub(Bree.SubstrateMock, :suspend_actor, fn _, _, _ -> {:ok, %{}} end)
    Mox.stub(Bree.RunnerMock, :put_session, fn _, _ -> {:ok, %{}} end)
    Mox.stub(Bree.RunnerMock, :send_acp, fn _, _ -> {:ok, %{}} end)
    Mox.stub(Bree.RunnerMock, :stream_log, fn _, _, _, _ -> Process.sleep(20) && :ok end)
  end

  def stop_agents do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Bree.Agents.ServerSupervisor),
        do: DynamicSupervisor.terminate_child(Bree.Agents.ServerSupervisor, pid)
  end

  def key(alg \\ "ES256", kid \\ "k1") do
    jwk =
      case alg do
        "ES256" -> JOSE.JWK.generate_key({:ec, "P-256"})
        "EdDSA" -> JOSE.JWK.generate_key({:okp, :Ed25519})
        _ -> JOSE.JWK.generate_key({:rsa, 2048})
      end

    public = jwk |> JOSE.JWK.to_public() |> JOSE.JWK.to_map() |> elem(1)
    %{alg: alg, kid: kid, private: jwk, public: Map.put(public, "kid", kid)}
  end

  def jwks(keys), do: %{"keys" => Enum.map(List.wrap(keys), & &1.public)}

  def org! do
    n = System.unique_integer([:positive])

    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Org", slug: "org-#{n}", atespace: "org-#{n}"})

    {user, owner} = Bree.Fixtures.member!(org, "ada#{n}", "owner")
    %{org: org, user: user, owner: Scope.new(org, owner)}
  end

  def instance_admin!(user) do
    Repo.system(fn ->
      Repo.insert!(%Bree.People.InstanceAdmin{user_id: user.id, granted_at: DateTime.utc_now()},
        on_conflict: :nothing
      )
    end)
  end

  def register!(scope, key, attrs \\ %{}) do
    name = "app#{System.unique_integer([:positive])}"

    {:ok, app} =
      Apps.register(
        scope,
        Map.merge(
          %{
            "name" => name,
            "jwks" => jwks(key),
            "mcp_url" => "https://mcp.example.com/mcp",
            "tools" => ["search"]
          },
          attrs
        )
      )

    app
  end

  def claims(app, org, overrides \\ %{}) do
    now = System.system_time(:second)

    %{
      "iss" => app.name,
      "aud" => @audience,
      "org" => org.slug,
      "iat" => now,
      "exp" => now + 60,
      "jti" => Ecto.UUID.generate(),
      "sub" => "u1",
      "name" => "Grace",
      "resource" => %{"id" => "record-1", "audience" => "staff"},
      "credential" => %{"access_token" => "cred-token", "expires_at" => now + 3600}
    }
    |> Map.merge(overrides)
    |> Map.reject(fn {_, v} -> v == :none end)
  end

  def sign(claims, key, header \\ %{}) do
    header = Map.merge(%{"alg" => key.alg, "kid" => key.kid}, header)
    {_, token} = JOSE.JWT.sign(key.private, header, claims) |> JOSE.JWS.compact()
    token
  end

  def assertion(app, org, key, overrides \\ %{}), do: sign(claims(app, org, overrides), key)

  def exchange(app, org, key, overrides \\ %{}),
    do: Tokens.exchange(assertion(app, org, key, overrides), @audience)
end
