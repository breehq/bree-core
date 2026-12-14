defmodule Bree.ExtensionHostingTest do
  use BreeWeb.ConnCase, async: false
  use Oban.Testing, repo: Bree.Repo.Postgres

  import Mox
  import Ecto.Query
  import Bree.TestExtensions, only: [manifest: 0, manifest: 1, pull_request: 2]

  alias Bree.{Events, Extensions, Repo, Scope}
  alias Bree.Builds.Build

  alias Bree.Extensions.{
    WorkflowInstance,
    Deliveries,
    Host,
    Hosting,
    HostedWorker,
    Router,
    Version
  }

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})

    {ada_user, ada} = Bree.Fixtures.member!(org, "ada", "owner")
    {bob_user, bob} = Bree.Fixtures.member!(org, "bob")
    Repo.put_org(org.id)

    Repo.get_by(Bree.Accounts.Principal, org_id: org.id, kind: "bree") ||
      Repo.insert!(%Bree.Accounts.Principal{
        org_id: org.id,
        kind: "bree",
        handle: "bree",
        name: "Bree"
      })

    repo = Bree.Fixtures.github!(org, ada)
    Bree.Fixtures.link_github!(ada_user, "ada")
    Bree.Fixtures.link_github!(bob_user, "bob")
    Bree.Fixtures.stub_github([])

    start_supervised!(Bree.FakeRunner)
    stub_with(Bree.RunnerMock, Bree.FakeRunner)

    {:ok, sandboxes} =
      Agent.start_link(fn -> %{builds: %{}, forks: %{}, trees: %{}, handler: nil} end)

    test = self()

    stub(Bree.BuilderMock, :source_entries, fn _org, tree ->
      case Agent.get(sandboxes, & &1.trees[tree]) do
        nil -> {:error, %{status: 404, error: "not_found", message: "tree #{tree}: unknown"}}
        entries -> {:ok, entries}
      end
    end)

    stub(Bree.SubstrateMock, :fork_actor, fn "acme", name, _template, tag ->
      Agent.update(sandboxes, &put_in(&1, [:forks, name], tag))
      send(test, {:forked, name, tag})
      {:ok, %{name: name}}
    end)

    stub(Bree.SubstrateMock, :put_egress_policy, fn "acme", name, rules ->
      send(test, {:egress, name, rules})
      {:ok, %{}}
    end)

    stub(Bree.SubstrateMock, :delete_actor, fn "acme", name ->
      send(test, {:deleted, name})
      {:ok, %{}}
    end)

    stub(Bree.SubstrateMock, :suspend_actor, fn "acme", name, :async ->
      send(test, {:suspended, name})
      {:ok, %{}}
    end)

    # Each sandbox's extension-worker answers as `bree-extension host` would,
    # with the extensions of the build it was forked from.
    Bree.FakeRunner.serve_services(fn {_, sandbox}, "extension-worker", spec ->
      only = get_in(spec, ["env", "BREE_EXTENSION"])

      fn method, path, body ->
        state = Agent.get(sandboxes, & &1)
        built = state.builds[state.forks[sandbox]] || %{}
        built = if only, do: Map.take(built, [only]), else: built

        case {method, String.split(path, "/", trim: true)} do
          {:get, []} ->
            {200, %{"protocol" => 2, "extensions" => built |> Map.keys() |> Enum.sort()}}

          {:post, [name, "describe"]} when is_map_key(built, name) ->
            {200, built[name]}

          {:post, [name, "handle"]} when is_map_key(built, name) ->
            body = Jason.decode!(body)
            send(test, {:handled, sandbox, body})
            {200, (state.handler || fn _, _ -> %{} end).(sandbox, body)}

          _ ->
            {404, %{"error" => "no route #{path}"}}
        end
      end
    end)

    on_exit(fn -> Bree.Clock.reset() end)

    %{
      org: org,
      ada: ada,
      bob: bob,
      repo: repo,
      scope: Scope.new(org, ada),
      member: Scope.new(org, bob),
      sandboxes: sandboxes
    }
  end

  @service %{"run" => "npx bree-extension host --root /opt/extensions", "port" => 8080}

  # A ready build of the extensions environment at `contents`, holding
  # `extensions` by name. Its source is `opts[:files]`, by path; by default
  # every extension's files are new in each build.
  defp built(ctx, contents, extensions, opts \\ []) do
    tag = "warm-" <> contents
    tree = :crypto.hash(:sha256, contents) |> Base.encode16(case: :lower)

    files =
      opts[:files] ||
        Map.merge(
          %{"package.json" => "{}", "package-lock.json" => "{}"},
          Map.new(Map.keys(extensions), &{"extensions/#{&1}/src/index.ts", contents})
        )

    entries =
      for {path, content} <- Map.put_new(files, ".bree/environments/extensions.yml", "v1"),
          do: %{
            "path" => path,
            "mode" => 0o100644,
            "hash" => :crypto.hash(:sha256, content) |> Base.encode16(case: :lower),
            "size" => byte_size(content)
          }

    Agent.update(ctx.sandboxes, fn s ->
      s |> put_in([:builds, tag], extensions) |> put_in([:trees, tree], entries)
    end)

    Repo.insert!(%Build{
      org_id: ctx.org.id,
      repository_id: ctx.repo.id,
      environment: "extensions",
      principal_id: Repo.get_by!(Bree.Accounts.Principal, org_id: ctx.org.id, kind: "bree").id,
      tree: tree,
      ref: "refs/heads/main",
      commit: commit(contents),
      digest: "digest-" <> contents,
      contents: contents,
      status: "ready",
      template: "template-" <> contents,
      warm_tag: tag,
      runtime: %{"services" => %{"extension-worker" => opts[:service] || @service}},
      finished_at: DateTime.utc_now()
    })
  end

  defp commit(contents), do: :crypto.hash(:sha, contents) |> Base.encode16(case: :lower)

  # A push of `contents` to main by `sender`, as GitHub delivers it and the push job handles it.
  defp pushed(ctx, contents, sender, type \\ "User") do
    stub(Bree.BuilderMock, :fetch_git, fn _, _, "main", _ ->
      {:ok,
       %{
         tree: String.duplicate("a", 64),
         commit: commit(contents),
         ref: "refs/heads/main",
         environments: ["extensions"],
         digests: %{"extensions" => "digest-" <> contents},
         contents: %{"extensions" => contents}
       }}
    end)

    delivery = UUIDv7.generate()
    connection = Repo.get!(Bree.Git.Repository, ctx.repo.id).connection_id

    {:ok, _} =
      Events.GitHub.record(connection, delivery, "push", %{
        "ref" => "refs/heads/main",
        "after" => commit(contents),
        "repository" => %{"id" => 555, "full_name" => "acme/api"},
        "sender" => %{"login" => sender, "type" => type}
      })

    :ok = Hosting.pushed(Repo.get!(Bree.Git.Repository, ctx.repo.id), "main", delivery)
    drain()
  end

  defp drain do
    Oban.drain_queue(queue: :extension_routing, with_recursion: true)
  end

  defp configure(ctx) do
    {:ok, _host} = Hosting.configure(ctx.scope, "acme/api")
    # The sync job reads the head; the tests push it themselves.
    Repo.delete_all(Oban.Job)
  end

  defp version(name, digest_prefix \\ "build:") do
    Repo.one!(
      from v in Version,
        join: e in Bree.Extensions.Extension,
        on: e.id == v.extension_id,
        where: e.name == ^name and like(v.digest, ^(digest_prefix <> "%")),
        order_by: [desc: v.inserted_at],
        limit: 1
    )
  end

  defp worker_of(%Version{id: id}), do: Repo.get_by!(HostedWorker, version_id: id)

  defp route_and_run(ctx) do
    Router.route(ctx.org.id)

    for a <- Repo.all(WorkflowInstance),
        a.status == "active",
        do: Deliveries.run(ctx.org.id, a.id)

    :ok
  end

  defp github(ctx, event, payload) do
    connection = Repo.get!(Bree.Git.Repository, ctx.repo.id).connection_id
    {:ok, e} = Events.GitHub.record(connection, UUIDv7.generate(), event, payload)
    e
  end

  defp call_action(token, headers) do
    conn =
      Enum.reduce(headers, build_conn(), fn {k, v}, c -> put_req_header(c, k, v) end)
      |> put_req_header("bree-token", token)
      |> put_req_header("content-type", "application/json")
      |> post("/ext/v1/log", Jason.encode!(%{"level" => "info", "message" => "hello"}))

    {conn.status, Jason.decode!(conn.resp_body)}
  end

  defp jwt(sandbox),
    do: "Bearer " <> Bree.SandboxJWT.sign(Bree.SandboxJWT.claims("acme", sandbox))

  describe "configuring" do
    test "only an owner, in person, names the extensions repository", ctx do
      assert {:error, :not_an_owner} = Hosting.configure(ctx.member, "acme/api")
      assert {:error, :not_found} = Hosting.configure(ctx.scope, "acme/nope")
      assert {:error, _} = Hosting.configure(ctx.scope, "acme/api", "Not An Env")

      assert {:ok, %Host{status: "waiting", environment: "extensions"}} =
               Hosting.configure(ctx.scope, "acme/api")

      assert [%{args: %{"host_id" => _}}] = all_enqueued(worker: Bree.Jobs.ExtensionHostSync)
      assert {:error, :not_an_owner} = Hosting.disable(ctx.member)
      assert :ok = Hosting.disable(ctx.scope)
      assert Hosting.show(ctx.scope) == nil
    end
  end

  describe "deploying" do
    test "an install waits for an owner; its worker alone serves it, and its calls must come from that worker",
         ctx do
      configure(ctx)
      built(ctx, "v1", %{"review-loop" => manifest(), "other" => manifest(%{"name" => "other"})})
      pushed(ctx, "v1", "ada")

      host = Repo.one!(Host)
      assert host.status == "deployed"
      assert host.head_pushed_by_id == ctx.ada.id

      # The extensions are listed and described in a throwaway sandbox with no egress.
      assert_received {:forked, "xd-" <> _ = lister, "warm-v1"}
      assert_received {:egress, ^lister, []}
      assert_received {:deleted, ^lister}

      v = version("review-loop")
      assert v.status == "pending"
      assert v.origin == "build"
      assert v.merged_by_id == ctx.ada.id
      assert v.worker_url == nil

      worker = worker_of(v)
      assert worker.status == "ready"
      target = {"acme", worker.sandbox_name}

      assert Bree.FakeRunner.services(target)["extension-worker"]["env"] == %{
               "BREE_EXTENSION" => "review-loop"
             }

      assert_received {:egress, name, [rule]} when name == worker.sandbox_name
      assert rule == Bree.Agents.Provisioner.core_rule()
      refute version("other").id == v.id
      refute worker_of(version("other")).sandbox_name == worker.sandbox_name

      {:ok, v} = Extensions.approve(ctx.scope, v.id)
      assert v.status == "active"

      test = self()

      Agent.update(ctx.sandboxes, fn s ->
        %{
          s
          | handler: fn sandbox, body ->
              token = body["delivery"]["token"]
              assert body["api"] == "http://core.test.svc:80/ext/v1"

              send(
                test,
                {:calls, sandbox,
                 [
                   call_action(token, []),
                   call_action(token, [{"authorization", jwt("t-someone-else")}]),
                   call_action(token, [{"authorization", jwt(sandbox)}])
                 ]}
              )

              %{"state" => %{"seen" => true}}
            end
        }
      end)

      github(ctx, "pull_request", pull_request("opened", 7))
      route_and_run(ctx)

      sandbox = worker.sandbox_name
      assert_received {:handled, ^sandbox, %{"delivery" => %{"kind" => "event"}}}
      assert_received {:calls, ^sandbox, [no_identity, someone_else, own]}
      assert {403, %{"error" => %{"code" => "denied"}}} = no_identity
      assert {403, %{"error" => %{"code" => "denied"}}} = someone_else
      assert {200, %{"ok" => true}} = own

      assert Repo.one!(from a in WorkflowInstance, where: a.key == "pr:555#7").state == %{
               "seen" => true
             }

      assert {:handle, 8080, "/review-loop/handle"} in Enum.map(
               Bree.FakeRunner.proxied(target),
               fn {m, p, path} -> {if(m == :post, do: :handle, else: m), p, path} end
             )
    end

    test "an upgrade a member merged that needs nothing new goes live once its worker is ready; anything more waits",
         ctx do
      configure(ctx)
      built(ctx, "v1", %{"review-loop" => manifest()})
      pushed(ctx, "v1", "ada")
      {:ok, v1} = Extensions.approve(ctx.scope, version("review-loop").id)

      built(ctx, "v2", %{
        "review-loop" => manifest(%{"sdk" => %{"name" => "test", "version" => "2"}})
      })

      pushed(ctx, "v2", "bob")
      v2 = version("review-loop")
      assert v2.status == "active"
      assert v2.merged_by_id == ctx.bob.id
      assert Repo.reload!(v1).status == "superseded"

      more =
        manifest(%{
          "permissions" => %{
            "repositories" => ["acme/api"],
            "github" => %{"pull_requests" => "write", "checks" => "read", "contents" => "read"}
          }
        })

      built(ctx, "v3", %{"review-loop" => more})
      pushed(ctx, "v3", "bob")
      assert version("review-loop").status == "pending"

      built(ctx, "v4", %{
        "review-loop" => manifest(%{"sdk" => %{"name" => "test", "version" => "4"}})
      })

      pushed(ctx, "v4", "mallory")
      v4 = version("review-loop")
      assert v4.status == "pending"
      assert v4.merged_by_id == nil

      built(ctx, "v5", %{
        "review-loop" => manifest(%{"sdk" => %{"name" => "test", "version" => "5"}})
      })

      pushed(ctx, "v5", "some-app[bot]", "Bot")
      assert version("review-loop").status == "pending"
      assert Repo.reload!(v2).status == "active"
    end

    test "the same extension again deploys nothing new; one the head no longer has is paused",
         ctx do
      configure(ctx)
      built(ctx, "v1", %{"review-loop" => manifest(), "other" => manifest(%{"name" => "other"})})
      pushed(ctx, "v1", "ada")
      for name <- ["review-loop", "other"], do: Extensions.approve(ctx.scope, version(name).id)
      before = Repo.aggregate(Version, :count)

      pushed(ctx, "v1", "bob")
      assert Repo.aggregate(Version, :count) == before

      built(ctx, "v2", %{"review-loop" => manifest()})
      pushed(ctx, "v2", "bob")

      other = Extensions.get(ctx.scope, "other")
      assert other.status == "paused"
      assert other.paused_reason == "removed from acme/api"
      assert version("review-loop").status == "active"
    end

    test "a build that is no longer the head's doesn't deploy, and the head's failed build is the host's error",
         ctx do
      configure(ctx)
      pushed(ctx, "v1", "ada")
      assert Repo.one!(Host).status == "waiting"

      stale = built(ctx, "v0", %{"review-loop" => manifest()})
      assert :ok = Hosting.deploy(ctx.org.id, stale.id)
      assert Repo.all(Version) == []

      failed =
        built(ctx, "v1", %{})
        |> Ecto.Changeset.change(status: "failed", error: "npm ci failed")
        |> Repo.update!()

      Hosting.build_finished(failed)
      assert %Host{status: "failed", error: "the build of " <> rest} = Repo.one!(Host)
      assert rest =~ "npm ci failed"
    end

    test "an environment without an extension-worker service, or a worker that describes itself differently, fails",
         ctx do
      configure(ctx)
      built(ctx, "v1", %{"review-loop" => manifest()}, service: %{"image" => "x", "port" => 1})
      pushed(ctx, "v1", "ada")
      assert %Host{status: "failed", error: error} = Repo.one!(Host)
      assert error =~ "no extension-worker command service"

      built(ctx, "v2", %{"review-loop" => manifest()})
      pushed(ctx, "v2", "ada")
      v = version("review-loop")

      # The worker's build now answers with another manifest.
      Agent.update(
        ctx.sandboxes,
        &put_in(&1, [:builds, "warm-v2", "review-loop", "state_version"], 9)
      )

      worker = worker_of(v) |> Ecto.Changeset.change(status: "starting") |> Repo.update!()
      assert {:error, message} = Hosting.start_worker(ctx.org.id, worker.id)
      assert message =~ "describes itself differently"
      assert Repo.reload!(worker).status == "failed"
      # Its sandbox won't serve: it's deleted.
      name = worker.sandbox_name
      assert_received {:deleted, ^name}
      assert Repo.reload!(v).status == "pending"
    end
  end

  describe "a version per extension" do
    defp files(changes \\ %{}) do
      Map.merge(
        %{
          "package.json" => "{}",
          "package-lock.json" => "lock 1",
          "tsconfig.base.json" => "{}",
          "extensions/review-loop/src/index.ts" => "review 1",
          "extensions/other/src/index.ts" => "other 1",
          "README.md" => "readme 1"
        },
        changes
      )
    end

    @both %{"review-loop" => manifest(), "other" => manifest(%{"name" => "other"})}

    defp both_live(ctx) do
      configure(ctx)
      built(ctx, "v1", @both, files: files())
      pushed(ctx, "v1", "ada")

      for name <- ["review-loop", "other"],
          do: {:ok, _} = Extensions.approve(ctx.scope, version(name).id)

      Phoenix.PubSub.subscribe(Bree.PubSub, Bree.Activity.topic(ctx.org.id))
      Map.new(["review-loop", "other"], &{&1, version(&1)})
    end

    defp deployed_versions do
      Repo.one!(
        from a in Bree.Audit.Event,
          where: a.action == "extension.deployed",
          order_by: [desc: a.inserted_at],
          limit: 1
      ).data["versions"]
    end

    test "a change to one extension's directory upgrades it alone", ctx do
      before = both_live(ctx)
      other_worker = worker_of(before["other"])

      built(ctx, "v2", @both,
        files: files(%{"extensions/review-loop/src/index.ts" => "review 2", "README.md" => "2"})
      )

      pushed(ctx, "v2", "bob")

      upgraded = version("review-loop")
      refute upgraded.id == before["review-loop"].id
      assert upgraded.status == "active"
      assert version("other").id == before["other"].id
      assert version("other").status == "active"
      assert worker_of(before["other"]) == other_worker
      assert deployed_versions() == [upgraded.digest]

      assert_received {:activity, %{kind: "extension.live", extension: "review-loop"}}
      refute_received {:activity, %{kind: "extension.live", extension: "other"}}

      assert [_] =
               for(
                 {:forked, "xw-" <> _, "warm-v2"} = m <-
                   Process.info(self(), :messages) |> elem(1),
                 do: m
               )
    end

    test "a change to a shared file or the environment's definition upgrades every extension",
         ctx do
      before = both_live(ctx)

      for {n, changes} <- [
            {"v2", %{"package-lock.json" => "lock 2"}},
            {"v3",
             %{"package-lock.json" => "lock 2", "tsconfig.base.json" => "{\"strict\": true}"}},
            {"v4",
             %{
               "package-lock.json" => "lock 2",
               "tsconfig.base.json" => "{\"strict\": true}",
               ".bree/environments/extensions.yml" => "v2"
             }}
          ] do
        built(ctx, n, @both, files: files(changes))
        pushed(ctx, n, "bob")
        assert length(deployed_versions()) == 2, "#{n} upgrades both"
      end

      for name <- ["review-loop", "other"] do
        refute version(name).id == before[name].id
        assert version(name).status == "active"
      end
    end

    test "an SDK upgrade is a new version even when the files are the same", ctx do
      before = both_live(ctx)

      built(
        ctx,
        "v2",
        %{
          @both
          | "other" =>
              manifest(%{"name" => "other", "sdk" => %{"name" => "test", "version" => "9"}})
        },
        files: files()
      )

      pushed(ctx, "v2", "bob")
      assert version("review-loop").id == before["review-loop"].id
      refute version("other").id == before["other"].id
    end

    test "the same files pushed again deploy nothing", ctx do
      before = both_live(ctx)
      count = Repo.aggregate(Version, :count)
      workers = Repo.aggregate(HostedWorker, :count)

      built(ctx, "v2", @both, files: files(%{"README.md" => "only the readme"}))
      pushed(ctx, "v2", "bob")

      assert Repo.aggregate(Version, :count) == count
      assert Repo.aggregate(HostedWorker, :count) == workers
      assert deployed_versions() == []
      assert Repo.one!(Host).deployed_build_id
      for name <- ["review-loop", "other"], do: assert(version(name).id == before[name].id)
      refute_received {:forked, "xw-" <> _, "warm-v2"}
      refute_received {:activity, %{kind: "extension.live"}}
    end

    test "an extension whose directory isn't named after it fails the deploy", ctx do
      configure(ctx)

      built(ctx, "v1", %{"review-loop" => manifest()},
        files: %{"package.json" => "{}", "extensions/reviews/src/index.ts" => "x"}
      )

      pushed(ctx, "v1", "ada")
      assert %Host{status: "failed", error: error} = Repo.one!(Host)
      assert error =~ "naming review-loop's version: the source has no extensions/review-loop/"
      assert Repo.all(Version) == []
    end

    test "an extension removed and then put back unchanged is resumed", ctx do
      before = both_live(ctx)

      built(ctx, "v2", %{"review-loop" => manifest()},
        files: Map.delete(files(), "extensions/other/src/index.ts")
      )

      pushed(ctx, "v2", "bob")
      assert Extensions.get(ctx.scope, "other").status == "paused"

      built(ctx, "v3", @both, files: files(%{"README.md" => "back"}))
      pushed(ctx, "v3", "bob")
      other = Extensions.get(ctx.scope, "other")
      assert other.status == "active"
      assert other.active_version_id == before["other"].id
    end
  end

  describe "a lost worker" do
    test "whose sandbox crashed is replaced from the same build, and serves again", ctx do
      configure(ctx)
      built(ctx, "v1", %{"review-loop" => manifest()})
      pushed(ctx, "v1", "ada")
      {:ok, v} = Extensions.approve(ctx.scope, version("review-loop").id)
      old = worker_of(v).sandbox_name

      stub(Bree.RunnerMock, :proxy, fn
        {"acme", ^old}, _, _, _, _, _ -> {:error, %{status: 500, message: "no answer"}}
        t, m, port, path, body, ms -> Bree.FakeRunner.proxy(t, m, port, path, body, ms)
      end)

      stub(Bree.SubstrateMock, :get_actor, fn "acme", ^old ->
        {:ok, %{name: old, state: :crashed, crash_message: "snapshot lost"}}
      end)

      assert {:error, _} = Hosting.call(v, "/handle", "{}", 1_000)
      assert_received {:deleted, ^old}

      w = worker_of(v)
      assert w.status == "starting"
      assert w.error =~ "snapshot lost"
      refute w.sandbox_name == old

      drain()
      w = worker_of(v)
      assert w.status == "ready"
      name = w.sandbox_name
      assert_received {:forked, ^name, "warm-v1"}

      assert {:ok, %{status: 200}} =
               Hosting.call(v, "/handle", Jason.encode!(%{"delivery" => %{}}), 1_000)
    end

    test "whose sandbox restores slowly is waited for before its service starts", ctx do
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      stub(Bree.RunnerMock, :info, fn
        {_, "xw-" <> _} = t ->
          if Agent.get_and_update(calls, &{&1, &1 + 1}) < 2,
            do: {:error, %{status: 503, message: "restoring"}},
            else: Bree.FakeRunner.info(t)

        t ->
          Bree.FakeRunner.info(t)
      end)

      configure(ctx)
      built(ctx, "v1", %{"review-loop" => manifest()})
      pushed(ctx, "v1", "ada")
      assert worker_of(version("review-loop")).status == "ready"
      assert Agent.get(calls, & &1) >= 3
    end

    test "that failed is restarted for a live version, at most once a minute", ctx do
      configure(ctx)
      built(ctx, "v1", %{"review-loop" => manifest()})
      pushed(ctx, "v1", "ada")
      {:ok, v} = Extensions.approve(ctx.scope, version("review-loop").id)
      w = worker_of(v)

      Repo.update_all(from(x in HostedWorker, where: x.id == ^w.id),
        set: [status: "failed", error: "post /v1/services returned 504"]
      )

      assert {:error, %{message: m}} = Hosting.call(v, "/handle", "{}", 1_000)
      assert m =~ "being restarted"
      assert worker_of(v).status == "failed"

      Repo.update_all(from(x in HostedWorker, where: x.id == ^w.id),
        set: [updated_at: DateTime.add(DateTime.utc_now(), -120)]
      )

      assert {:error, _} = Hosting.call(v, "/handle", "{}", 1_000)
      assert %{status: "starting", error: "restarted after: " <> _} = worker_of(v)
      drain()
      assert worker_of(v).status == "ready"
      refute worker_of(v).sandbox_name == w.sandbox_name
    end

    test "that's only slow is left alone", ctx do
      configure(ctx)
      built(ctx, "v1", %{"review-loop" => manifest()})
      pushed(ctx, "v1", "ada")
      {:ok, v} = Extensions.approve(ctx.scope, version("review-loop").id)
      old = worker_of(v).sandbox_name

      expect(Bree.RunnerMock, :proxy, fn _, _, _, _, _, _ ->
        {:error, %{status: 504, message: "timeout"}}
      end)

      expect(Bree.SubstrateMock, :get_actor, fn "acme", ^old ->
        {:ok, %{name: old, state: :running}}
      end)

      assert {:error, _} = Hosting.call(v, "/handle", "{}", 1_000)
      assert %{status: "ready", sandbox_name: ^old} = worker_of(v)
      refute_received {:deleted, ^old}
    end
  end

  describe "suspending workers" do
    setup ctx do
      configure(ctx)
      built(ctx, "v1", %{"review-loop" => manifest()})
      pushed(ctx, "v1", "ada")
      {:ok, v1} = Extensions.approve(ctx.scope, version("review-loop").id)
      %{v1: v1, worker: worker_of(v1)}
    end

    test "a worker is suspended once it's ready, and again as soon as its last call ends", ctx do
      name = ctx.worker.sandbox_name
      assert_received {:suspended, ^name}
      assert %{suspended_at: %DateTime{}, in_flight: 0} = Repo.reload!(ctx.worker)

      github(ctx, "pull_request", pull_request("opened", 7))
      route_and_run(ctx)

      assert_received {:handled, ^name, _}
      assert_received {:suspended, ^name}

      assert %{suspended_at: %DateTime{}, suspending_at: nil, in_flight: 0} =
               Repo.reload!(ctx.worker)
    end

    test "never while a call is in flight", ctx do
      name = ctx.worker.sandbox_name
      assert_received {:suspended, ^name}
      test = self()

      Agent.update(ctx.sandboxes, fn s ->
        %{
          s
          | handler: fn _sandbox, _body ->
              Hosting.sweep()
              Hosting.freeze(Repo.reload!(ctx.worker), ctx.v1, "acme")
              send(test, {:mid_call, Repo.reload!(ctx.worker)})
              %{}
            end
        }
      end)

      github(ctx, "pull_request", pull_request("opened", 7))
      route_and_run(ctx)

      assert_received {:mid_call, %{in_flight: 1, suspended_at: nil, suspending_at: nil}}
      assert_received {:suspended, ^name}
      refute_received {:suspended, ^name}
    end

    test "a call waits out a suspend under way, then resumes the sandbox", ctx do
      name = ctx.worker.sandbox_name
      assert_received {:suspended, ^name}

      Repo.update_all(from(w in HostedWorker, where: w.id == ^ctx.worker.id),
        set: [suspending_at: Bree.Clock.now()]
      )

      github(ctx, "pull_request", pull_request("opened", 7))

      running =
        Task.async(fn ->
          Repo.put_org(ctx.org.id)
          route_and_run(ctx)
        end)

      refute_receive {:handled, ^name, _}, 200

      Repo.update_all(from(w in HostedWorker, where: w.id == ^ctx.worker.id),
        set: [suspending_at: nil]
      )

      Task.await(running)
      assert_received {:handled, ^name, _}
    end

    test "the sweep clears a call or a suspend a stopped core node left unfinished", ctx do
      name = ctx.worker.sandbox_name
      assert_received {:suspended, ^name}
      long_ago = DateTime.add(Bree.Clock.now(), -3600)

      Repo.update_all(from(w in HostedWorker, where: w.id == ^ctx.worker.id),
        set: [in_flight: 2, last_active_at: long_ago, suspended_at: nil]
      )

      Hosting.sweep()
      assert_received {:suspended, ^name}
      assert %{in_flight: 0, suspended_at: %DateTime{}} = Repo.reload!(ctx.worker)

      Repo.update_all(from(w in HostedWorker, where: w.id == ^ctx.worker.id),
        set: [suspending_at: long_ago, suspended_at: nil]
      )

      Hosting.sweep()
      assert_received {:suspended, ^name}
      assert %{suspending_at: nil, suspended_at: %DateTime{}} = Repo.reload!(ctx.worker)

      Repo.update_all(from(w in HostedWorker, where: w.id == ^ctx.worker.id),
        set: [in_flight: 1, last_active_at: Bree.Clock.now(), suspended_at: nil]
      )

      Hosting.sweep()
      refute_received {:suspended, ^name}
    end

    test "the sweep retires workers of versions no longer live, and deletes their sandboxes",
         ctx do
      name = ctx.worker.sandbox_name
      assert_received {:suspended, ^name}

      built(ctx, "v2", %{
        "review-loop" => manifest(%{"sdk" => %{"name" => "test", "version" => "2"}})
      })

      pushed(ctx, "v2", "bob")
      assert Repo.reload!(ctx.v1).status == "superseded"

      Hosting.sweep(60_000)
      assert Repo.reload!(ctx.worker).status == "retired"
      refute_received {:suspended, ^name}
      Hosting.sweep(0)
      assert_received {:deleted, ^name}
      assert Repo.reload!(ctx.worker).status == "deleted"
      assert worker_of(version("review-loop")).status == "ready"
    end

    test "a retired worker finishes the delivery it was sent, then is suspended", ctx do
      name = ctx.worker.sandbox_name
      assert_received {:suspended, ^name}
      test = self()

      Agent.update(ctx.sandboxes, fn s ->
        %{
          s
          | handler: fn sandbox, body ->
              Repo.update_all(from(v in Version, where: v.id == ^ctx.v1.id),
                set: [status: "superseded"]
              )

              Hosting.sweep(60_000)
              worker = Repo.reload!(ctx.worker)
              call = call_action(body["delivery"]["token"], [{"authorization", jwt(sandbox)}])
              send(test, {:mid_delivery, worker, call})
              %{"state" => %{"seen" => true}}
            end
        }
      end)

      github(ctx, "pull_request", pull_request("opened", 7))
      route_and_run(ctx)

      assert_received {:mid_delivery, %{status: "retired", suspended_at: nil}, call}
      assert {200, %{"ok" => true}} = call

      assert Repo.one!(from a in WorkflowInstance, where: a.key == "pr:555#7").state == %{
               "seen" => true
             }

      assert_received {:suspended, ^name}
      assert %{status: "retired", suspended_at: %DateTime{}} = Repo.reload!(ctx.worker)
    end
  end

  describe "rolling back" do
    defp upgraded(ctx) do
      configure(ctx)
      built(ctx, "v1", %{"review-loop" => manifest()})
      pushed(ctx, "v1", "ada")
      {:ok, v1} = Extensions.approve(ctx.scope, version("review-loop").id)

      built(ctx, "v2", %{
        "review-loop" => manifest(%{"sdk" => %{"name" => "test", "version" => "2"}})
      })

      pushed(ctx, "v2", "bob")
      v2 = version("review-loop")
      assert v2.status == "active"
      {v1, v2}
    end

    test "to a version whose worker is still up goes live at once", ctx do
      {v1, v2} = upgraded(ctx)
      worker = worker_of(v1)

      assert {:ok, %Version{status: "active"}} = Extensions.approve(ctx.scope, v1.id)
      assert worker_of(v1).sandbox_name == worker.sandbox_name
      assert Repo.reload!(v2).status == "superseded"
    end

    for gone <- ["retired", "deleted"] do
      test "to a version whose worker was #{gone} starts a new one, and goes live once it's ready",
           ctx do
        {v1, v2} = upgraded(ctx)
        old = worker_of(v1)
        grace = if unquote(gone) == "deleted", do: 0, else: 60_000
        Hosting.sweep(grace)
        Hosting.sweep(grace)
        assert worker_of(v1).status == unquote(gone)

        assert {:ok, %Version{status: "pending"}} = Extensions.approve(ctx.scope, v1.id)
        assert Repo.reload!(v2).status == "active"
        w = worker_of(v1)
        assert %{status: "starting", retired_at: _} = w
        refute w.sandbox_name == old.sandbox_name

        drain()
        w = worker_of(v1)
        assert w.status == "ready"
        name = w.sandbox_name
        assert_received {:forked, ^name, "warm-v1"}
        assert Repo.reload!(v1).status == "active"
        assert Repo.reload!(v2).status == "superseded"
        assert Repo.one!(Bree.Extensions.Extension).active_version_id == v1.id
      end
    end

    test "by pushing the earlier code again redeploys that version, by the same rules", ctx do
      {v1, v2} = upgraded(ctx)
      Hosting.sweep(0)
      Hosting.sweep(0)
      assert worker_of(v1).status == "deleted"

      pushed(ctx, "v1", "bob")
      assert Repo.reload!(v1).status == "active"
      assert Repo.reload!(v1).merged_by_id == ctx.bob.id
      assert Repo.reload!(v2).status == "superseded"
      assert worker_of(v1).status == "ready"

      Hosting.sweep(0)
      Hosting.sweep(0)
      pushed(ctx, "v2", "mallory")
      assert %Version{status: "pending", merged_by_id: nil} = Repo.reload!(v2)
      assert Repo.reload!(v1).status == "active"
      assert worker_of(v2).status == "ready"
    end
  end

  # A workflow instance of the version's extension holding a live lease for a delivery
  # sent to `version_id`, or with no delivery, as a tool call's.
end
