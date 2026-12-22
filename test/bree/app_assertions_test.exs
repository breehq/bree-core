defmodule Bree.AppAssertionsTest do
  use Bree.DataCase, async: false

  @moduletag :capture_log

  alias Bree.{Apps, Repo, TestApp}
  alias Bree.Accounts.Principal
  alias Bree.Apps.{AccessToken, App, AssertionUse, Credential, Tokens}
  alias Bree.Conversations.Conversation
  alias Bree.People.User

  setup {Mox, :set_mox_global}

  setup do
    TestApp.quiet_agents()
    on_exit(&TestApp.stop_agents/0)
    org = TestApp.org!()
    key = TestApp.key()
    app = TestApp.register!(org.owner, key)
    Map.merge(org, %{key: key, app: app})
  end

  defp rows do
    Repo.system(fn ->
      for schema <- [AssertionUse, AccessToken, Credential, Conversation, Principal, User],
          do: Repo.aggregate(schema, :count)
    end)
  end

  defp refused(c, token, reason) do
    before = rows()
    assert {:error, ^reason} = Tokens.exchange(token, TestApp.audience())
    assert rows() == before
    c
  end

  defp claims(c, overrides), do: TestApp.claims(c.app, c.org, overrides)

  for alg <- ~w(ES256 RS256 PS256 EdDSA) do
    test "#{alg} assertions are accepted", c do
      key = TestApp.key(unquote(alg))
      app = TestApp.register!(c.owner, key)
      assert {:ok, %{access_token: "bree_app_" <> _}} = TestApp.exchange(app, c.org, key)
    end
  end

  test "a signature by another key is refused and leaves no row", c do
    refused(c, TestApp.sign(claims(c, %{}), TestApp.key()), :bad_signature)
  end

  test "alg none is refused", c do
    part = &(&1 |> Jason.encode!() |> Base.url_encode64(padding: false))
    token = part.(%{"alg" => "none", "kid" => "k1"}) <> "." <> part.(claims(c, %{})) <> "."
    refused(c, token, :unsupported_alg)
  end

  test "HS256 signed with the public key is refused", c do
    secret = JOSE.JWK.from_oct(Jason.encode!(c.key.public))

    {_, token} =
      secret
      |> JOSE.JWT.sign(%{"alg" => "HS256", "kid" => "k1"}, claims(c, %{}))
      |> JOSE.JWS.compact()

    refused(c, token, :unsupported_alg)
  end

  test "an unknown kid is refused", c do
    refused(c, TestApp.sign(claims(c, %{}), c.key, %{"kid" => "other"}), :unknown_kid)
  end

  test "wrong claims are refused and leave no row", c do
    now = System.system_time(:second)

    for {overrides, reason} <- [
          {%{"aud" => "https://elsewhere.example"}, :bad_audience},
          {%{"iss" => "nobody"}, :bad_issuer},
          {%{"iat" => now - 100, "exp" => now - 1}, :expired},
          {%{"iat" => now, "exp" => now + 301}, :lives_too_long},
          {%{"iat" => now + 120, "exp" => now + 180}, :issued_in_the_future},
          {%{"exp" => :none}, :expired},
          {%{"iat" => :none}, :issued_in_the_future},
          {%{"jti" => :none}, {:claim, :jti}},
          {%{"resource" => :none}, {:claim, :resource}},
          {%{"profile" => "unregistered"}, {:claim, :profile}},
          {%{"credential" => :none}, {:claim, :credential}},
          {%{"credential" => %{"access_token" => "c", "expires_at" => now - 1}},
           :credential_expired}
        ] do
      refused(c, TestApp.sign(claims(c, overrides), c.key), reason)
    end
  end

  test "another app's name can't be claimed with this app's key", c do
    other = TestApp.register!(c.owner, TestApp.key())
    refused(c, TestApp.sign(claims(c, %{"iss" => other.name}), c.key), :bad_signature)
  end

  test "an assertion works once", c do
    token = TestApp.sign(claims(c, %{}), c.key)
    assert {:ok, _} = Tokens.exchange(token, TestApp.audience())
    refused(c, token, :replayed)
  end

  test "of the same jti sent at once, one is accepted", c do
    token = TestApp.sign(claims(c, %{}), c.key)

    results =
      1..4
      |> Task.async_stream(fn _ -> Tokens.exchange(token, TestApp.audience()) end)
      |> Enum.map(fn {:ok, r} -> r end)

    assert [{:ok, _}] = Enum.filter(results, &match?({:ok, _}, &1))
    assert Enum.count(results, &(&1 == {:error, :replayed})) == 3
  end

  test "a token lasts at most 15 minutes and never past the credential", c do
    assert {:ok, %{expires_in: n}} = TestApp.exchange(c.app, c.org, c.key)
    assert n in 898..900

    soon = System.system_time(:second) + 100

    assert {:ok, %{expires_in: n}} =
             TestApp.exchange(c.app, c.org, c.key, %{
               "credential" => %{"access_token" => "c", "expires_at" => soon}
             })

    assert n in 97..100
  end

  test "a used assertion's id outlasts it, for nodes whose clocks differ", c do
    now = System.system_time(:second)
    assertion = TestApp.assertion(c.app, c.org, c.key, %{"exp" => now + 60})
    assert {:ok, _} = Tokens.exchange(assertion, TestApp.audience())

    [use] = Repo.system(fn -> Repo.all(Bree.Apps.AssertionUse) end)
    assert DateTime.to_unix(use.expires_at) >= now + 90
  end

  test "the credential is sealed, and deleted when it expires", c do
    assert {:ok, _} = TestApp.exchange(c.app, c.org, c.key)
    [row] = Repo.system(fn -> Repo.all(Credential) end)
    refute :binary.match(row.sealed, "cred-token") != :nomatch

    Repo.system(fn ->
      assert {:ok, "cred-token"} =
               Bree.Secrets.unseal(
                 row.org_id,
                 "app_credential:#{row.conversation_id}:#{row.app_id}",
                 row.sealed
               )

      Repo.update_all(Credential, set: [expires_at: DateTime.utc_now()])
    end)

    Tokens.sweep()
    assert [] == Repo.system(fn -> Repo.all(Credential) end)
  end

  test "an app that isn't on in the organization is refused", c do
    other = TestApp.org!()

    refused(
      c,
      TestApp.sign(claims(c, %{"org" => other.org.slug}), c.key),
      :not_on
    )

    {:ok, _} = Apps.remove_access(c.owner, c.app.name)
    refused(c, TestApp.sign(claims(c, %{}), c.key), :not_on)
  end

  test "an organization's own app is refused elsewhere, whatever access rows say", c do
    other = TestApp.org!()

    Repo.system(fn ->
      Repo.insert!(%Bree.Apps.Access{
        org_id: other.org.id,
        app_id: c.app.id,
        enabled_at: DateTime.utc_now()
      })
    end)

    refused(c, TestApp.sign(claims(c, %{"org" => other.org.slug}), c.key), :not_on)
  end

  test "turning access off or disabling ends tokens and credentials", c do
    for stop <- [&Apps.remove_access/2, &Apps.disable/2] do
      {:ok, _} = Apps.put_access(c.owner, c.app.name, %{})
      {:ok, _} = Apps.enable(c.owner, c.app.name)
      {:ok, %{access_token: token}} = TestApp.exchange(c.app, c.org, c.key)
      assert {:ok, _} = Tokens.authenticate(token)

      {:ok, _} = stop.(c.owner, c.app.name)

      assert :error == Tokens.authenticate(token)
      assert [] == Repo.system(fn -> Repo.all(Credential) end)
      assert [] == Repo.system(fn -> Repo.all(AccessToken) end)
    end
  end

  test "the app works by itself only with unattended tools listed", c do
    refused(c, TestApp.sign(claims(c, %{"sub" => :none}), c.key), :not_unattended)

    {:ok, _} =
      Apps.put_access(c.owner, c.app.name, %{"unattended_tools" => ["review"]})

    assert {:ok, %{access_token: token}} =
             TestApp.exchange(c.app, c.org, c.key, %{"sub" => :none})

    assert {:ok, %{principal: %{kind: "app", role: nil, user_id: nil}}} =
             Tokens.authenticate(token)
  end

  describe "keys from a URL" do
    setup c do
      test = self()
      {:ok, served} = Agent.start_link(fn -> TestApp.jwks(c.key) end)

      plug = fn conn, _ ->
        send(test, {:fetched, conn.request_path})

        case conn.request_path do
          "/redirect" ->
            conn
            |> Plug.Conn.put_resp_header("location", "/keys")
            |> Plug.Conn.send_resp(302, "")

          _ ->
            Plug.Conn.send_resp(conn, 200, Jason.encode!(Agent.get(served, & &1)))
        end
      end

      server =
        start_supervised!({Bandit, plug: {Bree.TestApp.Plug, plug}, port: 0, ip: :loopback})

      {:ok, {_, port}} = ThousandIsland.listener_info(server)
      %{served: served, url: "http://127.0.0.1:#{port}"}
    end

    defp later(app) do
      Repo.system(fn ->
        Repo.update_all(from(a in App, where: a.id == ^app.id),
          set: [jwks_tried_at: DateTime.add(DateTime.utc_now(), -61)]
        )
      end)
    end

    test "are cached, and fetched again for a new kid at most once a minute", c do
      app = TestApp.register!(c.owner, c.key, %{"jwks" => nil, "jwks_url" => c.url <> "/keys"})
      assert_received {:fetched, "/keys"}

      assert {:ok, _} = TestApp.exchange(app, c.org, c.key)
      refute_received {:fetched, _}

      next = TestApp.key("ES256", "k2")
      Agent.update(c.served, fn _ -> TestApp.jwks(next) end)

      assert {:error, :unknown_kid} = TestApp.exchange(app, c.org, next)
      refute_received {:fetched, _}

      later(app)
      assert {:ok, _} = TestApp.exchange(app, c.org, next)
      assert_received {:fetched, "/keys"}
    end

    test "no redirect is followed", c do
      app =
        TestApp.register!(c.owner, c.key, %{"jwks" => nil, "jwks_url" => c.url <> "/redirect"})

      assert_received {:fetched, "/redirect"}
      refute_received {:fetched, "/keys"}
      assert {:error, :unknown_kid} = TestApp.exchange(app, c.org, c.key)
    end

    test "a private address isn't called", c do
      previous = Application.get_env(:bree, Bree.MCP)
      on_exit(fn -> Application.put_env(:bree, Bree.MCP, previous) end)
      Application.put_env(:bree, Bree.MCP, Keyword.put(previous, :allow_private, false))

      app = TestApp.register!(c.owner, c.key, %{"jwks" => nil, "jwks_url" => c.url <> "/keys"})
      assert {:error, :unknown_kid} = TestApp.exchange(app, c.org, c.key)
      refute_received {:fetched, _}
    end
  end
end
