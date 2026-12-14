defmodule Bree.GitGatewayTest do
  use BreeWeb.ConnCase, async: false

  @moduletag :capture_log

  import Mox
  alias Bree.{SandboxJWT, Audit, Fixtures, Git, GitApp, InstanceSecrets, Repo, Scope}
  alias Bree.Accounts.{Organization, Principal}
  alias Bree.Agents.Agent
  alias Bree.Conversations.{Conversation, Message}
  alias Bree.Git.{Connection, Gateway, Repository}
  alias Bree.GitProviders.GitHub

  setup :verify_on_exit!

  @app Bree.GitProviders.GitHub.App
  @old String.duplicate("a", 40)
  @new String.duplicate("b", 40)
  @zero String.duplicate("0", 40)

  setup do
    n = System.unique_integer([:positive])

    org =
      Repo.system(fn ->
        Repo.insert!(%Organization{name: "Gw", slug: "gw-#{n}", atespace: "gw-#{n}"})
      end)

    {ada, owner} = Fixtures.member!(org, "ada", "owner")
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

    {:ok, _} =
      Git.link(
        ada.id,
        GitHub,
        %{provider: "github", subject: "1", login: "ada", name: nil, emails: []},
        %{
          access: "ghu_ada",
          access_expires_at: nil,
          refresh: nil,
          refresh_expires_at: nil
        }
      )

    ctx =
      Repo.with_org(org.id, fn ->
        conn =
          Repo.insert!(%Connection{
            org_id: org.id,
            provider: "github",
            host: "github.com",
            external_id: "7",
            account: "acme",
            created_by_id: owner.id
          })

        repo =
          Repo.insert!(%Repository{
            org_id: org.id,
            connection_id: conn.id,
            provider: "github",
            host: "github.com",
            external_id: "555",
            path: "acme/api",
            default_branch: "main"
          })

        conv = Repo.insert!(%Conversation{org_id: org.id, created_by_id: owner.id})

        agent = fn kind, sandbox ->
          Repo.insert!(%Agent{
            org_id: org.id,
            conversation_id: conv.id,
            kind: kind,
            harness: "claude-code",
            sandbox_name: sandbox,
            status: "ready"
          })
        end

        task_agent = agent.("task", "task-1")
        front = agent.("front", "front-1")

        Repo.insert!(%Bree.Tasks.Task{
          org_id: org.id,
          conversation_id: conv.id,
          agent_id: task_agent.id,
          requested_by_id: owner.id,
          repository_id: repo.id,
          ref: "refs/heads/main",
          commit: String.duplicate("c", 40),
          title: "t",
          intent: "i",
          status: "working"
        })

        msg =
          Repo.insert!(%Message{
            org_id: org.id,
            conversation_id: conv.id,
            agent_id: task_agent.id,
            principal_id: owner.id,
            source: "human",
            body: "go"
          })

        %{conv: conv, repo: repo, task_agent: task_agent, front: front, msg: msg}
      end)

    Req.Test.stub(@app, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(self(), {:token_request, conn.request_path, Jason.decode!(body)})

      conn
      |> Plug.Conn.put_status(201)
      |> Req.Test.json(%{token: "ghs_inst", expires_at: "x"})
    end)

    Map.merge(ctx, %{org: org, owner: owner, ada: ada})
  end

  defp token(ctx, sandbox \\ "task-1"), do: SandboxJWT.token(ctx.org.atespace, sandbox)

  # The agent acts for whoever sent it the latest message.
  defp acting_for(ctx, principal \\ nil) do
    Repo.with_org(ctx.org.id, fn ->
      Repo.insert!(%Message{
        org_id: ctx.org.id,
        agent_id: ctx.task_agent.id,
        principal_id: (principal || ctx.owner).id,
        source: "human",
        body: "go",
        status: "sent",
        sent_at: DateTime.utc_now()
      })
    end)
  end

  defp push_as(ctx, ref, new \\ @new),
    do:
      Gateway.authorize(token(ctx), "github.com/acme/api", "git-receive-pack", [
        %{"old" => @old, "new" => new, "ref" => ref}
      ])

  test "a fetch reads with a token for the task's repository alone, acting for someone or not",
       ctx do
    assert {:ok, grant} =
             Gateway.authorize(token(ctx), "github.com/acme/api", "git-upload-pack", nil)

    assert grant.upstream == "https://github.com/acme/api.git"
    assert grant.token == "ghs_inst"

    assert_received {:token_request, "/app/installations/7/access_tokens",
                     %{"repository_ids" => [555], "permissions" => %{"contents" => "read"}}}
  end

  test "a push acts as the person the agent acts for, at branches the repository allows", ctx do
    acting_for(ctx)

    assert {:ok, %{token: "ghu_ada", username: "x-access-token"}} =
             push_as(ctx, "refs/heads/bree/fix")

    assert {:error, {:forbidden, "pushes to main aren't allowed in acme/api; allowed: bree/*"}} =
             push_as(ctx, "refs/heads/main")

    assert {:error, {:forbidden, "Bree doesn't delete refs" <> _}} =
             push_as(ctx, "refs/heads/bree/fix", @zero)

    assert {:error, {:forbidden, "Bree pushes branches only" <> _}} = push_as(ctx, "refs/tags/v1")
  end

  test "an owner can allow other branches, or any", ctx do
    acting_for(ctx)
    scope = Scope.new(ctx.org, ctx.owner)

    assert {:ok, _} = Git.set_push_branches(scope, "acme/api", ["*"])
    assert {:ok, _} = push_as(ctx, "refs/heads/main")

    assert {:ok, _} = Git.set_push_branches(scope, "acme/api", ["feature/*", "release"])
    assert {:ok, _} = push_as(ctx, "refs/heads/feature/a/b")
    assert {:ok, _} = push_as(ctx, "refs/heads/release")
    assert {:error, {:forbidden, _}} = push_as(ctx, "refs/heads/release-2")

    assert {:error, :invalid_patterns} = Git.set_push_branches(scope, "acme/api", [])
    assert {:error, :invalid_patterns} = Git.set_push_branches(scope, "acme/api", ["a b"])
  end

  test "no push for nobody, and none for someone who hasn't linked an account", ctx do
    assert {:error, {:forbidden, "no one has sent the agent work, so there is no one to act for"}} =
             push_as(ctx, "refs/heads/bree/x")

    {_, bob} = Fixtures.member!(ctx.org, "bob")
    acting_for(ctx, bob)

    assert {:error,
            {:forbidden,
             "Bob hasn't linked a github account; they can run: bree auth link github"}} =
             push_as(ctx, "refs/heads/bree/x")
  end

  test "Bree's own work pushes with its app, for that repository alone", ctx do
    bree =
      Repo.with_org(ctx.org.id, fn ->
        Repo.insert!(%Principal{org_id: ctx.org.id, kind: "bree", handle: "bree", name: "Bree"})
      end)

    acting_for(ctx, bree)

    assert {:ok, %{token: "ghs_inst"}} = push_as(ctx, "refs/heads/bree/x")

    assert_received {:token_request, _,
                     %{"repository_ids" => [555], "permissions" => %{"contents" => "write"}}}
  end

  test "only the task's repository, only task agents, only verified sandboxes", ctx do
    assert {:error, {:forbidden, _}} =
             Gateway.authorize(token(ctx), "github.com/acme/other", "git-upload-pack", nil)

    assert {:error, {:forbidden, _}} =
             Gateway.authorize(
               token(ctx, "front-1"),
               "github.com/acme/api",
               "git-upload-pack",
               nil
             )

    assert {:error, :unauthorized} =
             Gateway.authorize(
               token(ctx, "nobody"),
               "github.com/acme/api",
               "git-upload-pack",
               nil
             )

    assert {:error, :unauthorized} =
             Gateway.authorize("not-a-jwt", "github.com/acme/api", "git-upload-pack", nil)
  end

  test "every decision is audited, and a forwarded push's result too", ctx do
    acting_for(ctx)
    {:ok, grant} = push_as(ctx, "refs/heads/bree/fix")
    {:error, _} = push_as(ctx, "refs/heads/main")
    assert :ok = Gateway.report(grant.decision_id, 200)

    actions =
      Repo.with_org(ctx.org.id, fn ->
        Repo.all(Audit.Event)
        |> Enum.filter(&String.starts_with?(&1.action, "git."))
        |> Enum.map(&{&1.action, &1.outcome})
      end)

    assert {"git.push", "ok"} in actions
    assert {"git.push", "denied"} in actions
    assert {"git.pushed", "ok"} in actions
  end

  describe "the endpoint" do
    test "answers bree-gitgw only, and never caches a grant", ctx do
      expect(Bree.TokenReviewMock, :review, 2, fn
        "gw", "bree-core" -> {:ok, "system:serviceaccount:bree-system:bree-gitgw"}
        "egress", "bree-core" -> {:ok, "system:serviceaccount:bree-system:bree-egress"}
      end)

      body = %{
        actor_token: token(ctx),
        repository: "github.com/acme/api",
        service: "git-upload-pack"
      }

      call = fn sa ->
        build_conn()
        |> put_req_header("authorization", "Bearer " <> sa)
        |> post("/internal/v0/git/authorize", body)
      end

      conn = call.("gw")
      assert %{"token" => "ghs_inst", "decision_id" => _} = json_response(conn, 200)
      assert get_resp_header(conn, "cache-control") == ["no-store"]
      assert json_response(call.("egress"), 401)
    end
  end
end
