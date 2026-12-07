defmodule Bree.GitTest do
  use Bree.DataCase, async: false
  use Oban.Testing, repo: Bree.Repo.Postgres

  import Mox

  alias Bree.{
    Builds,
    Fixtures,
    Git,
    GitApp,
    InstanceSecrets,
    People,
    Repo,
    Scope
  }

  alias Bree.Git.UserTokens
  alias Bree.GitProviders.GitHub

  setup :set_mox_global
  setup :verify_on_exit!

  @app Bree.GitProviders.GitHub.App

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, {:shared, self()})

    {:ok, org} =
      Bree.Fixtures.create_organization(%{
        name: "Gitorg",
        slug: "gitorg",
        atespace: "bree-gitorg"
      })

    {ada, owner} = Fixtures.member!(org, "ada", "owner")
    {bob, member} = Fixtures.member!(org, "bob", "member")

    pem = JOSE.JWK.generate_key({:rsa, 2048}) |> JOSE.JWK.to_pem() |> elem(1)

    Repo.system(fn ->
      Repo.insert!(%GitApp{
        provider: "github",
        host: "github.com",
        app_id: "42",
        slug: "bree-test",
        name: "Bree test",
        client_id: "Iv1.test",
        owner: "acme",
        html_url: "https://github.com/apps/bree-test",
        created_by_id: ada.id
      })
    end)

    InstanceSecrets.put("git.github.github.com.private_key", pem, nil)
    InstanceSecrets.put("git.github.github.com.client_secret", "cs", nil)

    %{org: org, ada: ada, bob: bob, owner: Scope.new(org, owner), member: Scope.new(org, member)}
  end

  defp link(user, login \\ "ada-gh", subject \\ "1001") do
    info = %{provider: "github", subject: subject, login: login, name: nil, emails: []}

    tokens = %{
      access: "ghu_#{login}",
      access_expires_at: nil,
      refresh: nil,
      refresh_expires_at: nil
    }

    Git.link(user.id, GitHub, info, tokens)
  end

  defp stub_github(routes) do
    Req.Test.stub(@app, fn conn ->
      key = {conn.method, conn.request_path}

      case Map.fetch(routes, key) do
        {:ok, {status, body}} ->
          conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)

        :error ->
          conn
          |> Plug.Conn.put_status(404)
          |> Req.Test.json(%{message: "no stub for #{inspect(key)}"})
      end
    end)
  end

  @installations %{
    {"GET", "/user/installations"} =>
      {200,
       %{
         "installations" => [
           %{"id" => 7, "app_id" => 42, "account" => %{"login" => "acme"}},
           %{"id" => 8, "app_id" => 99, "account" => %{"login" => "someone-elses-app"}}
         ]
       }}
  }

  describe "linking" do
    test "an identity belongs to one person, and a person has one per provider", %{
      ada: ada,
      bob: bob
    } do
      assert {:ok, %{login: "ada-gh"}} = link(ada)
      assert {:ok, _} = link(ada)
      assert {:error, :linked_to_someone_else} = link(bob)
      assert {:error, :other_account_linked} = link(ada, "ada-two", "1002")
      assert {:ok, "ghu_ada-gh"} = UserTokens.access(ada.id, GitHub)
      assert {:error, :not_linked} = UserTokens.access(bob.id, GitHub)
      assert [%{provider: "github", login: "ada-gh"}] = People.identities(ada)
    end

    test "an expired token is refreshed; a dead refresh token means linking again", %{ada: ada} do
      past = DateTime.add(DateTime.utc_now(), -10)

      tokens = %{
        access: "old",
        access_expires_at: past,
        refresh: "ghr_1",
        refresh_expires_at: nil
      }

      :ok = UserTokens.put(ada.id, GitHub, tokens)

      stub_github(%{
        {"POST", "/login/oauth/access_token"} =>
          {200,
           %{
             access_token: "new",
             expires_in: 28_800,
             refresh_token: "ghr_2",
             refresh_token_expires_in: 15_000_000
           }}
      })

      assert {:ok, "new"} = UserTokens.access(ada.id, GitHub)
      assert {:ok, "new"} = UserTokens.access(ada.id, GitHub)

      :ok = UserTokens.put(ada.id, GitHub, %{tokens | access_expires_at: past})

      stub_github(%{
        {"POST", "/login/oauth/access_token"} => {200, %{error: "bad_refresh_token"}}
      })

      assert {:error, :not_linked} = UserTokens.access(ada.id, GitHub)
    end

    test "two requests for an expired token refresh it once", %{ada: ada} do
      :ok =
        UserTokens.put(ada.id, GitHub, %{
          access: "old",
          access_expires_at: DateTime.add(DateTime.utc_now(), -10),
          refresh: "ghr_1",
          refresh_expires_at: nil
        })

      {:ok, used} = Agent.start_link(fn -> [] end)

      # A refresh token works once, and the answer takes a while.
      Req.Test.stub(@app, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        %{"refresh_token" => token} = URI.decode_query(body)
        first? = Agent.get_and_update(used, &{token not in &1, [token | &1]})
        Process.sleep(200)

        if first?,
          do:
            Req.Test.json(conn, %{access_token: "new", expires_in: 28_800, refresh_token: "r2"}),
          else: Req.Test.json(conn, %{error: "bad_refresh_token"})
      end)

      results =
        1..2
        |> Enum.map(fn _ -> Task.async(fn -> UserTokens.access(ada.id, GitHub) end) end)
        |> Task.await_many()

      assert results == [{:ok, "new"}, {:ok, "new"}]
      assert Agent.get(used, & &1) == ["ghr_1"]
    end
  end

  describe "a push" do
    test "is owed to each repository it moved, once, and tried until it's handled", ctx do
      repo = Fixtures.github!(ctx.org, ctx.owner.principal)
      Fixtures.stub_github([])

      Repo.with_org(ctx.org.id, fn ->
        Repo.insert!(%Bree.Accounts.Principal{
          org_id: ctx.org.id,
          kind: "bree",
          handle: "bree",
          name: "Bree"
        })
      end)

      push = fn installation ->
        ~s({"ref":"refs/heads/main","deleted":false,"repository":{"id":555},"installation":{"id":#{installation}}})
      end

      delivery = %{id: Ecto.UUID.generate(), event: "push"}
      assert :accepted = Bree.GitWebhooks.receive(GitHub, delivery, push.(7))
      assert :duplicate = Bree.GitWebhooks.receive(GitHub, delivery, push.(7))

      args = %{org_id: ctx.org.id, repository_id: repo.id, branch: "main", delivery: delivery.id}
      assert [job] = all_enqueued(worker: Bree.Jobs.Push, args: args)

      expect(Bree.BuilderMock, :fetch_git, fn _, _, "main", _ ->
        {:error, %{status: 503, error: "unavailable", message: "the builder is down"}}
      end)

      assert {:error, "fetching main of acme/api failed" <> _} =
               perform_job(Bree.Jobs.Push, job.args)

      expect(Bree.BuilderMock, :fetch_git, fn _, _, "main", _ ->
        {:ok, %{tree: "t", commit: "c", ref: "refs/heads/main", environments: [], digests: %{}}}
      end)

      assert :ok = perform_job(Bree.Jobs.Push, job.args)
    end

    test "is owed only through the connection its repository was added under", ctx do
      Fixtures.github!(ctx.org, ctx.owner.principal)

      {:ok, other} =
        Bree.Fixtures.create_organization(%{name: "Other", slug: "other", atespace: "bree-other"})

      {_, mallory} = Fixtures.member!(other, "mallory", "owner")

      Repo.with_org(other.id, fn ->
        Repo.insert!(%Bree.Git.Connection{
          org_id: other.id,
          provider: "github",
          host: "github.com",
          external_id: "8",
          account: "mallory",
          created_by_id: mallory.id
        })
      end)

      push =
        ~s({"ref":"refs/heads/main","deleted":false,"repository":{"id":555},"installation":{"id":8}})

      delivery = %{id: Ecto.UUID.generate(), event: "push"}
      assert :accepted = Bree.GitWebhooks.receive(GitHub, delivery, push)
      assert [] = all_enqueued(worker: Bree.Jobs.Push)

      unconnected = String.replace(push, ~s("id":8), ~s("id":9))

      assert :ignored =
               Bree.GitWebhooks.receive(
                 GitHub,
                 %{delivery | id: Ecto.UUID.generate()},
                 unconnected
               )
    end
  end

  describe "connections" do
    test "need a linked account, and only offer installations of this install's app", %{
      owner: owner,
      ada: ada
    } do
      assert {:error, {:not_linked, "github"}} = Git.connect(owner, "github", nil)

      {:ok, _} = link(ada)
      stub_github(@installations)

      assert {:error, :not_connectable} = Git.connect(owner, "github", "8")
      assert {:ok, %{external_id: "7", account: "acme"}} = Git.connect(owner, "github", nil)
      assert {:ok, %{external_id: "7"}, :unchanged} = Git.connect(owner, "github", "7")
      assert [%{account: "acme"}] = Git.connections(owner)
    end

    test "an installation belongs to one organization", %{owner: owner, ada: ada} do
      {:ok, _} = link(ada)
      stub_github(@installations)
      {:ok, _} = Git.connect(owner, "github", "7")

      {:ok, other} =
        Bree.Fixtures.create_organization(%{
          name: "Other",
          slug: "otherorg",
          atespace: "bree-otherorg"
        })

      {carol, carol_p} = Fixtures.member!(other, "carol", "owner")
      {:ok, _} = link(carol, "carol-gh", "1003")
      assert {:error, :already_connected} = Git.connect(Scope.new(other, carol_p), "github", "7")
    end

    test "members can't connect", %{member: member} do
      assert {:error, :not_an_owner} = Git.connect(member, "github", nil)
    end

    test "an unknown provider is refused, not defaulted", %{owner: owner} do
      assert {:error, :unknown_provider} = Git.connect(owner, "gitlab", nil)
    end
  end

  describe "repositories" do
    setup %{owner: owner, ada: ada} do
      {:ok, _} = link(ada)
      stub_github(@installations)
      {:ok, _} = Git.connect(owner, "github", "7")
      :ok
    end

    test "are added through their owner's connection, keyed by the provider's id", %{
      owner: owner,
      org: org
    } do
      stub_github(%{
        {"POST", "/app/installations/7/access_tokens"} =>
          {201, %{token: "ghs_meta", expires_at: "x"}},
        {"GET", "/repos/acme/api"} =>
          {200, %{id: 555, full_name: "acme/api", default_branch: "trunk"}}
      })

      assert {:ok, %{external_id: "555", path: "acme/api", default_branch: "trunk"}} =
               Git.add_repository(owner, "acme/api")

      assert {:ok, %{path: "acme/api"}} = Git.get_repository(org.id, "github.com/acme/api")
      assert {:error, :no_connection} = Git.add_repository(owner, "elsewhere/api")
      assert {:error, :invalid_path} = Git.add_repository(owner, "api")
    end

    test "a build from a repository fetches with a read-only token for that repository", %{
      owner: owner
    } do
      stub_github(%{
        {"POST", "/app/installations/7/access_tokens"} =>
          {201, %{token: "ghs_read", expires_at: "x"}},
        {"GET", "/repos/acme/api"} =>
          {200, %{id: 555, full_name: "acme/api", default_branch: "trunk"}}
      })

      {:ok, _} = Git.add_repository(owner, "acme/api")
      tree = String.duplicate("b", 64)

      expect(Bree.BuilderMock, :fetch_git, fn _org,
                                              "https://github.com/acme/api.git",
                                              "trunk",
                                              cred ->
        assert cred == %{username: "x-access-token", token: "ghs_read"}

        {:ok,
         %{
           tree: tree,
           commit: "abc123",
           ref: "refs/heads/trunk",
           environments: ["demo"],
           digests: %{"demo" => "d-demo"}
         }}
      end)

      stub(Bree.BuilderMock, :build, fn _, _, _ ->
        {:error, %{status: 422, error: "invalid", message: "no", body: %{}}}
      end)

      assert {:ok, build} =
               Builds.start(owner, "acme/api", nil, nil, follow: true)

      assert %{tree: ^tree, commit: "abc123", ref: "refs/heads/trunk", environment: "demo"} =
               build

      assert build.repository_id
      build_id = build.id
      assert_receive {:build_event, ^build_id, %{event: "failed"}}, 2_000
    end
  end
end
