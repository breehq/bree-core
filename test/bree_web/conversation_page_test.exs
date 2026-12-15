defmodule BreeWeb.ConversationPageTest do
  use BreeWeb.ConnCase, async: false

  import Mox
  import Ecto.Query
  alias Bree.{Agents, Fixtures, Repo, TestGitHub}
  alias Bree.Approvals.Approval
  alias Bree.Conversations.Conversation
  alias Bree.GitHub.Thread
  alias Bree.Tasks.Task

  setup :set_mox_global

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, {:shared, self()})
    Req.Test.set_req_test_to_shared()
    start_supervised!(Bree.FakeRunner)
    previous = Application.get_env(:bree, Bree.Runner)
    Application.put_env(:bree, Bree.Runner, impl: Bree.FakeRunner)
    on_exit(fn -> Application.put_env(:bree, Bree.Runner, previous) end)

    stub(Bree.SubstrateMock, :create_actor, fn _, name, _ -> {:ok, %{name: name}} end)
    stub(Bree.SubstrateMock, :put_egress_policy, fn _, _, _ -> {:ok, %{}} end)
    stub(Bree.SubstrateMock, :delete_actor, fn _, name -> {:ok, %{name: name}} end)
    stub(Bree.SubstrateMock, :suspend_actor, fn _, _, :async -> {:ok, %{}} end)

    {:ok, org} = Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})
    {ada_user, ada} = Fixtures.member!(org, "ada", "owner")
    {bob_user, bob} = Fixtures.member!(org, "bob")
    {carol_user, _carol} = Fixtures.member!(org, "carol")
    {dan_user, _dan} = Fixtures.member!(org, "dan")
    Repo.put_org(org.id)

    Repo.insert!(%Bree.Runtimes.Runtime{
      org_id: org.id,
      status: "ready",
      template: "sandbox-test",
      spec_digest: "test"
    })

    scope = Bree.Scope.new(org, ada)
    {:ok, _} = Bree.Secrets.put(scope, "anthropic", "anthropic_oauth_token", "sk-ant-oat-test")
    repo = Fixtures.github!(org, ada)
    Fixtures.link_github!(ada_user, "ada", "1001")
    Fixtures.link_github!(bob_user, "bob", "1002")
    Fixtures.link_github!(carol_user, "carol", "1003")

    start_supervised!({TestGitHub, self()})
    TestGitHub.stub()
    TestGitHub.readers(["ada", "bob"])

    conversation =
      Repo.insert!(%Conversation{org_id: org.id, created_by_id: ada.id, title: "Login is broken"})

    Agents.create_agent!(org, conversation.id, "front")

    Repo.insert!(%Thread{
      org_id: org.id,
      connection_id: repo.connection_id,
      repository_id: repo.id,
      conversation_id: conversation.id,
      number: 12,
      kind: "issue"
    })

    task =
      Repo.insert!(%Task{
        org_id: org.id,
        conversation_id: conversation.id,
        agent_id: Agents.create_agent!(org, nil, "task").id,
        repository_id: repo.id,
        requested_by_id: ada.id,
        title: "Fix the login",
        intent: "fix",
        status: "working",
        ref: "refs/heads/bree/fix",
        commit: String.duplicate("a", 40),
        branch: "bree/fix"
      })

    approval = fn attrs ->
      Repo.insert!(
        struct(
          Approval,
          Map.merge(
            %{
              org_id: org.id,
              kind: "tool_call",
              status: "pending",
              title: "Run the deploy tool",
              summary: "deploy to staging",
              task_id: task.id,
              conversation_id: conversation.id,
              deciders: "person",
              expires_at: DateTime.add(DateTime.utc_now(), 3600)
            },
            attrs
          )
        )
      )
    end

    for_ada = approval.(%{principal_id: ada.id, title: "Ada's tool call"})
    for_bob = approval.(%{principal_id: bob.id, title: "Bob's tool call"})

    network =
      approval.(%{
        kind: "network_access",
        principal_id: bob.id,
        deciders: "person_or_owners",
        title: "Reach registry.example.com",
        details: %{"hosts" => ["registry.example.com"]},
        conversation_id: nil
      })

    %{
      org: org,
      users: %{ada: ada_user, bob: bob_user, carol: carol_user, dan: dan_user},
      conversation: conversation,
      task: task,
      for_ada: for_ada,
      for_bob: for_bob,
      network: network
    }
  end

  defp stopped(tries) do
    cond do
      DynamicSupervisor.which_children(Bree.Agents.ServerSupervisor) == [] -> :ok
      tries == 0 -> flunk("an agent's server is still running")
      true -> Process.sleep(10) && stopped(tries - 1)
    end
  end

  defp csrf(html), do: Regex.run(~r/name="_csrf_token" value="([^"]+)"/, html) |> List.last()

  defp as(user), do: build_conn() |> init_test_session(user_id: user.id)

  defp page(ctx, user), do: as(user) |> get("/conversations/#{ctx.conversation.id}")

  test "people who are signed out are sent to sign in, and come back", ctx do
    conn = get(build_conn(), "/conversations/#{ctx.conversation.id}")
    assert redirected_to(conn) == "/signin"
    assert get_session(conn, :return_to) == "/conversations/#{ctx.conversation.id}"
  end

  test "only members who can read the repository see it", ctx do
    {:ok, other} =
      Fixtures.create_organization(%{name: "Other", slug: "other", atespace: "other"})

    {zed, _} = Fixtures.member!(other, "zed", "owner")

    assert html_response(page(ctx, zed), 404) =~ "There&#39;s no such conversation"

    assert html_response(as(zed) |> get("/conversations/#{Ecto.UUID.generate()}"), 404) =~
             "no such conversation"

    assert html_response(as(zed) |> get("/conversations/not-a-uuid"), 404) =~ "Not found"

    # Carol's linked account can't read acme/api; Dan has none linked.
    assert html_response(page(ctx, ctx.users.carol), 403) =~ "your linked GitHub account can"
    assert html_response(page(ctx, ctx.users.dan), 403) =~ "acme/api"

    html = html_response(page(ctx, ctx.users.bob), 200)
    assert html =~ "Login is broken"
    assert html =~ ~s(href="https://github.com/acme/api/issues/12">acme/api#12</a>)
  end

  test "each person sees the approvals they may see, and buttons on those they may decide", ctx do
    html = html_response(page(ctx, ctx.users.ada), 200)
    assert html =~ "Ada&#39;s tool call"
    assert html =~ "Bob&#39;s tool call"
    assert html =~ "Reach registry.example.com"
    assert html =~ ~s(/approvals/#{ctx.for_ada.id}/approve)
    assert html =~ ~s(/approvals/#{ctx.for_ada.id}/decline)
    refute html =~ ~s(/approvals/#{ctx.for_bob.id}/approve)
    # Owners decide network access, but the baseline only through the API.
    assert html =~ ~s(/approvals/#{ctx.network.id}/approve)
    assert html =~ ~s(name="option" value="task")
    refute html =~ ~s(value="baseline")
    assert html =~ "Fix the login"
    assert html =~ "/tasks/#{ctx.task.id}/stop"
    assert html =~ "/tasks/#{ctx.task.id}/cancel"
    assert html =~ "Close task"
    assert html =~ "bree tasks show #{ctx.task.id}"

    html = html_response(page(ctx, ctx.users.bob), 200)
    refute html =~ "Ada&#39;s tool call"
    assert html =~ ~s(/approvals/#{ctx.for_bob.id}/approve)
    assert html =~ "1 more approval waits for other people."
  end

  test "approving and declining go through approvals, as the person", ctx do
    conn = page(ctx, ctx.users.ada)
    token = conn |> html_response(200) |> csrf()

    conn =
      post(conn, "/conversations/#{ctx.conversation.id}/approvals/#{ctx.for_ada.id}/approve", %{
        "_csrf_token" => token,
        "option" => "session"
      })

    assert redirected_to(conn) == "/conversations/#{ctx.conversation.id}?done=approved"
    assert %Approval{status: "approved", decision: "session"} = Repo.reload!(ctx.for_ada)

    assert Repo.reload!(ctx.for_ada).decided_by_id ==
             Repo.get_by!(Bree.Accounts.Principal, handle: "ada").id

    assert html_response(get(conn, "/conversations/#{ctx.conversation.id}?done=approved"), 200) =~
             "Approved."

    conn = page(ctx, ctx.users.bob)
    token = conn |> html_response(200) |> csrf()

    conn =
      post(conn, "/conversations/#{ctx.conversation.id}/approvals/#{ctx.for_bob.id}/decline", %{
        "_csrf_token" => token
      })

    assert redirected_to(conn) =~ "done=declined"
    assert %Approval{status: "declined"} = Repo.reload!(ctx.for_bob)

    # What isn't theirs to see, or is decided already, isn't decided here.
    conn = page(ctx, ctx.users.bob)
    token = conn |> html_response(200) |> csrf()

    conn =
      post(conn, "/conversations/#{ctx.conversation.id}/approvals/#{ctx.network.id}/approve", %{
        "_csrf_token" => token,
        "option" => "baseline"
      })

    assert html_response(conn, 409) =~
             "bree approvals approve #{ctx.network.id} --option baseline"

    assert %Approval{status: "pending"} = Repo.reload!(ctx.network)

    conn = page(ctx, ctx.users.bob)
    token = conn |> html_response(200) |> csrf()

    conn =
      post(conn, "/conversations/#{ctx.conversation.id}/approvals/#{ctx.for_ada.id}/decline", %{
        "_csrf_token" => token
      })

    assert html_response(conn, 409) =~ "That approval isn&#39;t pending in this conversation."
  end

  test "a person who may decide only some options is refused the others", ctx do
    Repo.update_all(from(a in Approval, where: a.id == ^ctx.for_bob.id),
      set: [deciders: "owners"]
    )

    conn = page(ctx, ctx.users.bob)
    html = html_response(conn, 200)
    refute html =~ ~s(/approvals/#{ctx.for_bob.id}/approve)

    conn =
      post(conn, "/conversations/#{ctx.conversation.id}/approvals/#{ctx.for_bob.id}/approve", %{
        "_csrf_token" => csrf(html)
      })

    assert html_response(conn, 409) =~ "only an owner can decide this"
    assert %Approval{status: "pending"} = Repo.reload!(ctx.for_bob)
  end

  test "a form without the page's token is refused", ctx do
    conn = page(ctx, ctx.users.ada) |> recycle() |> put_private(:plug_skip_csrf_protection, false)

    assert_error_sent 403, fn ->
      post(conn, "/conversations/#{ctx.conversation.id}/approvals/#{ctx.for_ada.id}/approve", %{})
    end

    assert %Approval{status: "pending"} = Repo.reload!(ctx.for_ada)
  end

  test "an idle task says it's done for now and when it closes by itself", ctx do
    ctx.task |> Ecto.Changeset.change(status: "idle") |> Repo.update!()
    html = html_response(page(ctx, ctx.users.bob), 200)
    assert html =~ "Done for now"
    assert html =~ "It closes by itself"
    assert html =~ "without activity"
    assert html =~ "/tasks/#{ctx.task.id}/cancel"
    refute html =~ "/tasks/#{ctx.task.id}/stop"
  end

  test "people who may stop a task stop or cancel it", ctx do
    conn = page(ctx, ctx.users.bob)
    token = conn |> html_response(200) |> csrf()

    conn =
      post(conn, "/conversations/#{ctx.conversation.id}/tasks/#{ctx.task.id}/cancel", %{
        "_csrf_token" => token
      })

    assert redirected_to(conn) =~ "done=cancelled"
    assert %Task{status: "cancelled"} = Repo.reload!(ctx.task)

    assert [_] =
             Repo.all(
               from e in Bree.Audit.Event,
                 where: e.action == "task.cancelled" and e.subject_id == ^ctx.task.id
             )

    html = html_response(page(ctx, ctx.users.bob), 200)
    refute html =~ "/tasks/#{ctx.task.id}/cancel"
    assert html =~ "<h2>Closed</h2>"
    assert html =~ "No open tasks."

    conn =
      post(
        page(ctx, ctx.users.bob),
        "/conversations/#{ctx.conversation.id}/tasks/#{ctx.task.id}/stop",
        %{
          "_csrf_token" => token
        }
      )

    assert html_response(conn, 403) =~ "You can&#39;t stop that task from here."
    stopped(500)
  end
end
