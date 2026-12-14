defmodule Bree.BuildsTest do
  use Bree.DataCase, async: false
  use Oban.Testing, repo: Bree.Repo.Postgres

  import Mox
  import Ecto.Query
  alias Bree.{Builds, Fixtures, Scope}
  alias Bree.Builds.Build

  setup :set_mox_global
  setup :verify_on_exit!

  @tree String.duplicate("a", 64)
  @runtime %{
    "services" => %{
      "db" => %{"run" => "postgres", "ready" => "pg_isready"},
      "cache" => %{"run" => "redis", "ready" => "true"}
    },
    "warm" => %{"services" => ["db"], "run" => "psql -f seed.sql"},
    "workspace" => %{
      "cpu_millicores" => 2000,
      "memory_bytes" => 2_147_483_648,
      "capabilities" => ["CHOWN"]
    }
  }

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, {:shared, self()})

    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "bree-acme"})

    {_, owner} = Fixtures.member!(org, "ada", "owner")
    {_, member} = Fixtures.member!(org, "bob", "member")
    repo = Fixtures.github!(org, owner)
    Fixtures.stub_github([])

    stub(Bree.BuilderMock, :fetch_git, fn _, _, _, _ ->
      {:ok,
       %{
         tree: @tree,
         commit: String.duplicate("c", 40),
         ref: "refs/heads/main",
         environments: ["demo", "web"],
         digests: %{"demo" => "d-demo", "web" => "d-web"}
       }}
    end)

    %{org: org, owner: Scope.new(org, owner), member: Scope.new(org, member), repo: repo}
  end

  defp built(image, runtime \\ @runtime) do
    expect(Bree.BuilderMock, :build, fn _org, %{environment: "demo", tree: @tree}, fun ->
      fun.(%{"event" => "step", "step" => "postgres", "status" => "running"})
      fun.(%{"event" => "step", "step" => "postgres", "status" => "done", "seconds" => 24.1})
      {:ok, %{"event" => "built", "image" => image, "runtime" => runtime}}
    end)
  end

  @image_runtime %{
    "services" => %{
      "pg" => %{
        "image" => "localhost:5001/orgs/x/images/docker.io/library/postgres@sha256:9",
        "env" => %{"POSTGRES_HOST_AUTH_METHOD" => "trust"},
        "capabilities" => ["CHOWN", "SETUID"],
        "port" => 5432
      }
    },
    "warm" => nil,
    "workspace" => %{"capabilities" => []}
  }

  defp substrate_ok do
    stub(Bree.SubstrateMock, :create_atespace, fn "bree-acme" -> {:ok, :ok} end)

    stub(Bree.SubstrateMock, :get_actor_template, fn _, _ ->
      {:ok, %{golden_tag: "g", error: nil}}
    end)

    stub(Bree.SubstrateMock, :create_actor, fn _, name, _ -> {:ok, %{name: name}} end)
    stub(Bree.SubstrateMock, :suspend_actor, fn _, _, :sync -> {:ok, %{}} end)
    stub(Bree.SubstrateMock, :create_tag, fn _, _, _ -> {:ok, :ok} end)
    stub(Bree.SubstrateMock, :get_tag, fn _, _ -> {:ok, %{ready: true}} end)
    stub(Bree.SubstrateMock, :delete_actor, fn _, _ -> {:ok, %{}} end)
    stub(Bree.SubstrateMock, :get_actor, fn _, name -> {:ok, %{name: name, state: :running}} end)
    stub(Bree.RunnerMock, :info, fn _ -> {:ok, %{"features" => []}} end)

    stub(Bree.RunnerMock, :exec, fn _, %{command: "IFS=:" <> _} ->
      {:ok, %{"exit_code" => 0}}
    end)
  end

  # The image has git: the warm stage checks for it before anything else runs.
  defp git_found(answer \\ %{"exit_code" => 0}) do
    expect(Bree.RunnerMock, :exec, fn _, %{command: "IFS=:" <> _} -> {:ok, answer} end)
  end

  defp await(build) do
    assert_receive {:build_event, id, %{event: e}}
                   when id == build.id and e in ["ready", "failed"],
                   2_000

    Builds.get(build.org_id, build.id)
  end

  test "a build: image, template, warm stage, tag; then workspaces fork from it", ctx do
    built("localhost:5001/orgs/x/environments/demo@sha256:1")
    substrate_ok()
    test = self()

    expect(Bree.SubstrateMock, :create_actor_template, fn "bree-acme", "env-" <> _, t ->
      [c] = t.containers
      send(test, {:template, c.image, c.security_context.capabilities.add, t.resources.limits})
      {:ok, :ok}
    end)

    expect(Bree.RunnerMock, :start_services, fn {"bree-acme", "warm-" <> _}, services ->
      assert Map.keys(services) == ["db"]
      {:ok, %{}}
    end)

    git_found()

    expect(Bree.RunnerMock, :exec, fn _, %{command: "set -e\npsql -f seed.sql"} ->
      {:ok, %{"exit_code" => 0, "output" => "INSERT 50000", "seconds" => 1.2}}
    end)

    {:ok, build} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)

    assert %Build{status: "ready", template: "env-" <> _, warm_tag: "warm-" <> _} =
             build = await(build)

    assert build.steps["postgres"]["status"] == "done"

    assert_received {:template, "localhost:5001/orgs/x/environments/demo@sha256:1", caps, limits}
    assert caps == ["NET_BIND_SERVICE", "CHOWN"]
    assert limits.memory_bytes == 2_147_483_648

    assert %{repository_id: repo_id, environment: "demo", commit: "ccc" <> _} = build
    assert repo_id == ctx.repo.id
    assert {:ok, {template, tag}} = Builds.template(build)
    assert {template, tag} == {build.template, build.warm_tag}
  end

  test "what the builder reports for the audit log is recorded, attributed to the build's principal",
       ctx do
    expect(Bree.BuilderMock, :build, fn _org, _request, fun ->
      fun.(%{
        "event" => "audit",
        "step" => "tools",
        "action" => "build.step_egress",
        "data" => %{
          "step" => "tools",
          "connections" => [
            %{"host" => "deb.debian.org", "port" => 80, "decision" => "allowed", "count" => 3}
          ]
        }
      })

      fun.(%{"event" => "audit", "action" => "build.anything_else", "data" => %{}})
      {:ok, %{"event" => "failed", "message" => "stop here"}}
    end)

    {:ok, build} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)
    await(build)

    events =
      Bree.Repo.with_org(ctx.org.id, fn ->
        Bree.Repo.all(from e in Bree.Audit.Event, where: like(e.action, "build.%"))
      end)

    egress = Enum.find(events, &(&1.action == "build.step_egress"))
    assert egress.principal_id == ctx.owner.principal.id
    assert [%{"host" => "deb.debian.org", "count" => 3}] = egress.data["connections"]
    refute Enum.any?(events, &(&1.action == "build.anything_else"))
  end

  test "a forced build tells the builder what to rerun, and the audit log keeps it", ctx do
    test = self()

    expect(Bree.BuilderMock, :build, fn _org, request, _fun ->
      send(test, {:request, request})
      {:ok, %{"event" => "failed", "message" => "stop here"}}
    end)

    {:ok, build} =
      Builds.start(ctx.owner, "acme/api", nil, "demo",
        follow: true,
        rerun: ["seed"],
        no_cache: false
      )

    await(build)
    assert_received {:request, %{rerun: ["seed"], no_cache: false}}
    assert Builds.get(ctx.org.id, build.id).options == %{"rerun" => ["seed"]}

    forced =
      Bree.Repo.with_org(ctx.org.id, fn ->
        Bree.Repo.one(from e in Bree.Audit.Event, where: e.action == "build.forced")
      end)

    assert forced.data == %{"rerun" => ["seed"]}
    assert forced.principal_id == ctx.owner.principal.id
  end

  describe "secrets (ADR 0025)" do
    setup ctx do
      Bree.Repo.with_org(ctx.org.id, fn ->
        {:ok, _} =
          Bree.Secrets.set(ctx.owner, "seed-key", "s3cret", %{"mount" => true}, grant: true)

        {:ok, _} =
          Bree.Secrets.set(
            ctx.owner,
            "npm",
            "tok",
            %{
              "egress" => %{
                "hosts" => ["npm.example.com"],
                "header" => "Authorization",
                "prefix" => "Bearer ",
                "for" => ["builds"]
              },
              "refs" => "any"
            },
            grant: true
          )

        {:ok, _} =
          Bree.Secrets.set(
            ctx.owner,
            "elsewhere",
            "no",
            %{"mount" => true, "repositories" => ["acme/api"]},
            grant: true
          )

        {:ok, _} = Bree.Secrets.set(ctx.owner, "unused", "x", nil)
      end)

      :ok
    end

    defp requested(test) do
      expect(Bree.BuilderMock, :build, fn _org, request, _fun ->
        send(test, {:request, request})
        {:ok, %{"event" => "failed", "message" => "stop here"}}
      end)
    end

    test "a default-branch build gets the secrets its grants allow", ctx do
      requested(self())
      {:ok, build} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)
      await(build)

      assert_received {:request, %{trusted: true, secrets: secrets}}
      assert secrets.versions == %{"elsewhere" => 1, "seed-key" => 1}

      assert Enum.sort_by(secrets.mounts, & &1.name) == [
               %{name: "elsewhere", version: 1, value: Base.encode64("no")},
               %{name: "seed-key", version: 1, value: Base.encode64("s3cret")}
             ]

      assert secrets.credentials == [
               %{
                 name: "npm",
                 version: 1,
                 hosts: ["npm.example.com"],
                 header: "Authorization",
                 value: "Bearer tok",
                 secret: "tok"
               }
             ]

      released =
        Bree.Repo.with_org(ctx.org.id, fn ->
          Bree.Repo.one(from e in Bree.Audit.Event, where: e.action == "build.secrets_released")
        end)

      assert released.principal_id == ctx.owner.principal.id
      assert released.data["mounts"] == ["elsewhere@1", "seed-key@1"]
      refute inspect(released.data) =~ "s3cret"
    end

    test "another branch's build gets no mounted secret until an owner approves it", ctx do
      stub(Bree.BuilderMock, :fetch_git, fn _, _, _, _ ->
        {:ok,
         %{
           tree: @tree,
           commit: String.duplicate("c", 40),
           ref: "refs/heads/feature",
           environments: ["demo"],
           digests: %{"demo" => "d-demo"}
         }}
      end)

      requested(self())
      {:ok, build} = Builds.start(ctx.owner, "acme/api", "feature", "demo", follow: true)
      build = await(build)

      assert_received {:request, %{trusted: false, secrets: secrets}}
      assert secrets.versions == %{"elsewhere" => 1, "seed-key" => 1}
      assert secrets.mounts == []
      assert [%{name: "npm"}] = secrets.credentials

      assert {:error, :not_an_owner} = Builds.approve(ctx.member, build.id, ["seed-key"])
      assert {:error, {:unknown_secret, "nope"}} = Builds.approve(ctx.owner, build.id, ["nope"])

      requested(self())
      {:ok, approved} = Builds.approve(ctx.owner, build.id, ["seed-key"])
      Builds.subscribe(approved.id)
      approved = await(approved)

      assert approved.ref == "refs/heads/feature"
      assert_received {:request, %{trusted: false, secrets: %{mounts: [%{name: "seed-key"}]}}}

      # Later builds of the environment keep it.
      requested(self())
      {:ok, again} = Builds.start(ctx.owner, "acme/api", "feature", "demo", follow: true)
      await(again)
      assert_received {:request, %{trusted: false, secrets: %{mounts: [%{name: "seed-key"}]}}}

      assert [%{repository: "acme/api", environment: "demo", secret: "seed-key", id: id}] =
               Builds.approvals(ctx.owner)

      assert {:error, :not_an_owner} = Builds.revoke(ctx.member, id)
      assert {:ok, _} = Builds.revoke(ctx.owner, id)
      assert Builds.approvals(ctx.owner) == []

      requested(self())
      {:ok, revoked} = Builds.start(ctx.owner, "acme/api", "feature", "demo", follow: true)
      revoked = await(revoked)
      assert_received {:request, %{trusted: false, secrets: %{mounts: []}}}
      assert revoked.error =~ "didn't receive elsewhere, seed-key"

      assert revoked.error =~
               "bree builds approve #{revoked.id} --secret elsewhere --secret seed-key"
    end

    test "deleting a secret ends its approvals", ctx do
      stub(Bree.BuilderMock, :fetch_git, fn _, _, _, _ ->
        {:ok,
         %{
           tree: @tree,
           commit: String.duplicate("c", 40),
           ref: "refs/heads/feature",
           environments: ["demo"],
           digests: %{"demo" => "d-demo"}
         }}
      end)

      requested(self())
      {:ok, build} = Builds.start(ctx.owner, "acme/api", "feature", "demo", follow: true)
      build = await(build)
      requested(self())
      {:ok, approved} = Builds.approve(ctx.owner, build.id, ["seed-key"])
      Builds.subscribe(approved.id)
      await(approved)
      assert [_] = Builds.approvals(ctx.owner)

      {:ok, _} =
        Bree.Repo.with_org(ctx.org.id, fn -> Bree.Secrets.remove(ctx.owner, "seed-key") end)

      assert Builds.approvals(ctx.owner) == []
    end
  end

  test "only owners evict tool caches, and evictions are audited", ctx do
    expect(Bree.BuilderMock, :evict_tool_cache, fn org_id, "npm" ->
      assert org_id == ctx.org.id
      :ok
    end)

    assert {:error, :not_an_owner} = Builds.evict_tool_cache(ctx.member, "npm")
    assert :ok = Builds.evict_tool_cache(ctx.owner, "npm")

    evicted =
      Bree.Repo.with_org(ctx.org.id, fn ->
        Bree.Repo.one(from e in Bree.Audit.Event, where: e.action == "tool_cache.evicted")
      end)

    assert evicted.data == %{"name" => "npm"}
  end

  test "a build a restart interrupted is resumed, not failed", ctx do
    test = self()

    stub(Bree.BuilderMock, :build, fn _org, request, _fun ->
      send(test, {:resumed, request.build})
      {:ok, %{"event" => "failed", "message" => "stop here"}}
    end)

    build =
      Bree.Repo.with_org(ctx.org.id, fn ->
        Bree.Repo.insert!(%Build{
          org_id: ctx.org.id,
          repository_id: ctx.repo.id,
          environment: "demo",
          principal_id: ctx.owner.principal.id,
          tree: @tree,
          digest: "d-demo",
          ref: "refs/heads/main",
          commit: String.duplicate("c", 40),
          status: "building"
        })
      end)

    Builds.subscribe(build.id)
    # A build this young may be about to get its run.
    :ok = Builds.sweep()
    refute_receive {:resumed, _}, 100

    assert :ok = perform_job(Bree.Jobs.Sweep, %{what: "builds"}, queue: :sweeps)
    refute_receive {:resumed, _}, 100
    :ok = Builds.sweep(0)
    id = build.id
    assert_receive {:resumed, ^id}, 2_000
    assert %Build{status: "failed", error: "stop here"} = await(build)
  end

  test "a running build can be cancelled, by its owner or whoever started it", ctx do
    test = self()

    stub(Bree.BuilderMock, :build, fn _org, _request, _fun ->
      send(test, :building)
      Process.sleep(:infinity)
    end)

    expect(Bree.BuilderMock, :cancel_build, fn org_id, _id ->
      assert org_id == ctx.org.id
      :ok
    end)

    {:ok, build} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)
    assert_receive :building, 2_000
    assert {:error, :forbidden} = Builds.cancel(ctx.member, build.id)

    assert {:ok, %Build{status: "failed", error: "the build was cancelled"}} =
             Builds.cancel(ctx.owner, build.id)

    assert {:error, :not_running} = Builds.cancel(ctx.owner, build.id)
    assert [] = Registry.lookup(Bree.Builds.Runs, build.id)

    cancelled =
      Bree.Repo.with_org(ctx.org.id, fn ->
        Bree.Repo.one(from e in Bree.Audit.Event, where: e.action == "build.cancelled")
      end)

    assert cancelled.principal_id == ctx.owner.principal.id
  end

  test "a running build with a run is left to it", ctx do
    test = self()

    stub(Bree.BuilderMock, :build, fn _org, _request, _fun ->
      send(test, {:building, self()})

      receive do
        :go -> {:ok, %{"event" => "failed", "message" => "stop here"}}
      end
    end)

    {:ok, build} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)
    assert_receive {:building, run}, 2_000
    :ok = Builds.sweep(0)
    refute_receive {:building, _}, 200
    send(run, :go)
    await(build)
  end

  test "a build that was cancelled while it ran can't become ready", ctx do
    substrate_ok()
    stub(Bree.SubstrateMock, :create_actor_template, fn _, _, _ -> {:ok, :ok} end)

    # Cancelled where its run isn't: nothing stops the run but the build's status.
    test = self()

    stub(Bree.BuilderMock, :build, fn _org, request, _fun ->
      build = Builds.get(ctx.org.id, request.build)
      {:ok, _} = Builds.mark_failed(build, "the build was cancelled")
      send(test, {:run, self()})
      {:ok, %{"event" => "built", "image" => "img@sha256:7", "runtime" => @image_runtime}}
    end)

    {:ok, build} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)
    assert_receive {:run, run}, 2_000
    ref = Process.monitor(run)
    assert_receive {:DOWN, ^ref, :process, ^run, _}, 2_000
    id = build.id
    refute_received {:build_event, ^id, %{event: "ready"}}

    assert %Build{status: "failed", error: "the build was cancelled", template: nil} =
             Builds.get(ctx.org.id, build.id)
  end

  test "a build's steps are kept as they finish", ctx do
    test = self()

    stub(Bree.BuilderMock, :build, fn _org, _request, fun ->
      fun.(%{"event" => "step", "step" => "postgres", "status" => "done", "seconds" => 24.1})
      send(test, {:stepped, self()})

      receive do
        :go -> {:ok, %{"event" => "failed", "message" => "stop here"}}
      end
    end)

    {:ok, build} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)
    assert_receive {:stepped, run}, 2_000

    assert %{"postgres" => %{"status" => "done", "seconds" => 24.1}} =
             Builds.get(ctx.org.id, build.id).steps

    send(run, :go)
    assert %Build{status: "failed", steps: %{"postgres" => _}} = await(build)
  end

  describe "ownership (ADR 0028)" do
    defp instance(age_s) do
      id = Ecto.UUID.generate()

      Bree.Repo.Postgres.query!(
        """
        INSERT INTO core_instances (id, node, version, started_at, heartbeat_at)
        VALUES ($1, 'other@host', '0', now(), now() - make_interval(secs => $2))
        """,
        [Ecto.UUID.dump!(id), age_s]
      )

      id
    end

    defp give(ctx, build, instance_id) do
      Bree.Repo.with_org(ctx.org.id, fn ->
        Bree.Repo.query!(
          """
          INSERT INTO coordinator_claims AS c (kind, key, org_id, instance_id, epoch, inserted_at, updated_at)
          VALUES ('build', $1, $2, $3, nextval('coordinator_epochs'), now(), now())
          ON CONFLICT (kind, key) DO UPDATE SET instance_id = EXCLUDED.instance_id, epoch = EXCLUDED.epoch
          """,
          [build.id, Ecto.UUID.dump!(ctx.org.id), Ecto.UUID.dump!(instance_id)]
        )
      end)
    end

    defp running(ctx, attrs \\ []) do
      Bree.Repo.with_org(ctx.org.id, fn ->
        Bree.Repo.insert!(
          struct(
            %Build{
              org_id: ctx.org.id,
              repository_id: ctx.repo.id,
              environment: "demo",
              principal_id: ctx.owner.principal.id,
              tree: @tree,
              digest: "d-demo",
              ref: "refs/heads/main",
              commit: String.duplicate("c", 40),
              status: "building"
            },
            attrs
          )
        )
      end)
    end

    test "a build another live instance runs is left to it; one whose owner is gone is resumed",
         ctx do
      test = self()

      stub(Bree.BuilderMock, :build, fn _org, request, _fun ->
        send(test, {:resumed, request.build})
        {:ok, %{"event" => "failed", "message" => "stop here"}}
      end)

      build = running(ctx)
      give(ctx, build, instance(1))
      Builds.subscribe(build.id)
      :ok = Builds.sweep(0)
      {:ok, run} = Builds.Run.start(ctx.org, build, resume: true)
      ref = Process.monitor(run)
      assert_receive {:DOWN, ^ref, :process, ^run, :normal}, 2_000
      refute_received {:resumed, _}

      give(ctx, build, instance(60))
      :ok = Builds.sweep(0)
      id = build.id
      assert_receive {:resumed, ^id}, 2_000
      assert %Build{status: "failed"} = await(build)
    end

    @tag :capture_log
    test "a run whose build was taken over changes it no more", ctx do
      test = self()

      stub(Bree.BuilderMock, :build, fn _org, request, _fun ->
        give(ctx, Builds.get(ctx.org.id, request.build), instance(1))
        send(test, {:run, self()})
        {:ok, %{"event" => "built", "image" => "img@sha256:8", "runtime" => @image_runtime}}
      end)

      {:ok, build} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)
      assert_receive {:run, run}, 2_000
      ref = Process.monitor(run)
      assert_receive {:DOWN, ^ref, :process, ^run, {%Bree.Claims.Lost{}, _}}, 2_000
      assert %Build{status: "building", image: nil} = Builds.get(ctx.org.id, build.id)
    end

    test "the warm sandbox is named after its run's epoch, and gone when the stage ends", ctx do
      built("img@sha256:9")
      substrate_ok()
      test = self()
      expect(Bree.SubstrateMock, :create_actor_template, fn _, _, _ -> {:ok, :ok} end)
      expect(Bree.RunnerMock, :start_services, fn _, _ -> {:ok, %{}} end)

      git_found()

      expect(Bree.RunnerMock, :exec, fn {_, sandbox}, body ->
        send(test, {:warming, sandbox, Bree.Runner.epoch(), body})
        {:ok, %{"exit_code" => 0}}
      end)

      stub(Bree.SubstrateMock, :delete_actor, fn _, name ->
        send(test, {:deleted, name})
        {:ok, %{}}
      end)

      {:ok, build} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)
      assert %Build{status: "ready", warm_sandbox: nil} = await(build)
      assert_received {:warming, sandbox, epoch, body}
      assert sandbox =~ ~r/^warm-[0-9a-f]{12}-#{epoch}$/
      refute Map.has_key?(body, :id)
      assert_received {:deleted, ^sandbox}
    end

    test "a resumed build carries on in its warm sandbox when the runner keeps keyed execs",
         ctx do
      built("img@sha256:10")
      substrate_ok()
      test = self()
      stub(Bree.SubstrateMock, :create_actor_template, fn _, _, _ -> {:ok, :ok} end)
      stub(Bree.RunnerMock, :info, fn _ -> {:ok, %{"features" => ["epoch", "exec_id"]}} end)
      stub(Bree.RunnerMock, :start_services, fn _, _ -> {:ok, %{}} end)

      stub(Bree.SubstrateMock, :create_actor, fn _, name, _ ->
        send(test, {:created, name})
        {:error, Bree.Substrate.Error.new(:already_exists, "exists")}
      end)

      stub(Bree.SubstrateMock, :delete_actor, fn _, name ->
        send(test, {:deleted, name})
        {:ok, %{}}
      end)

      git_found()

      expect(Bree.RunnerMock, :exec, fn {_, sandbox}, body ->
        send(test, {:warming, sandbox, body})
        {:ok, %{"exit_code" => 0}}
      end)

      build = running(ctx, status: "warming", warm_sandbox: "warm-000000000000-7")
      Builds.subscribe(build.id)
      :ok = Builds.sweep(0)
      assert %Build{status: "ready"} = await(build)

      id = "warm-" <> build.id
      assert_received {:warming, "warm-000000000000-7", %{id: ^id}}
      assert_received {:created, "warm-000000000000-7"}
      # Deleted once, when the stage ended.
      assert_received {:deleted, "warm-000000000000-7"}
      refute_received {:deleted, _}
    end

    test "a resumed build starts its warm stage over when the runner can't say how it went",
         ctx do
      built("img@sha256:11")
      substrate_ok()
      test = self()
      stub(Bree.SubstrateMock, :create_actor_template, fn _, _, _ -> {:ok, :ok} end)
      stub(Bree.RunnerMock, :start_services, fn _, _ -> {:ok, %{}} end)

      stub(Bree.SubstrateMock, :delete_actor, fn _, name ->
        send(test, {:deleted, name})
        {:ok, %{}}
      end)

      git_found()

      expect(Bree.RunnerMock, :exec, fn {_, sandbox}, _ ->
        send(test, {:warming, sandbox})
        {:ok, %{"exit_code" => 0}}
      end)

      build = running(ctx, status: "warming", warm_sandbox: "warm-000000000000-7")
      Builds.subscribe(build.id)
      :ok = Builds.sweep(0)
      assert %Build{status: "ready"} = await(build)
      assert_received {:deleted, "warm-000000000000-7"}
      assert_received {:warming, sandbox}
      refute sandbox == "warm-000000000000-7"
    end
  end

  test "build settings: owners set how long executors stay warm, and builds carry it", ctx do
    assert Builds.settings(ctx.org.id).executor_idle_minutes == nil

    assert {:error, :not_an_owner} =
             Builds.put_settings(ctx.member, %{"executor_idle_minutes" => 60})

    assert {:error, %Ecto.Changeset{}} =
             Builds.put_settings(ctx.owner, %{"executor_idle_minutes" => -1})

    assert {:ok, _} = Builds.put_settings(ctx.owner, %{"executor_idle_minutes" => 60})
    assert {:ok, _} = Builds.put_settings(ctx.owner, %{"executor_idle_minutes" => 90})
    assert Builds.settings(ctx.org.id).executor_idle_minutes == 90

    test = self()

    expect(Bree.BuilderMock, :build, fn _org, request, _fun ->
      send(test, {:idle, request.executor_idle_seconds})
      {:ok, %{"event" => "failed", "message" => "stop here"}}
    end)

    {:ok, build} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)
    await(build)
    assert_received {:idle, 5400}
  end

  test "an image service runs beside the workspace, and the build waits for it before its snapshot",
       ctx do
    built("img@sha256:5", @image_runtime)
    substrate_ok()
    test = self()

    expect(Bree.SubstrateMock, :create_actor_template, fn _, _, t ->
      send(test, {:containers, t.containers})
      {:ok, :ok}
    end)

    expect(Bree.RunnerMock, :start_services, fn _, services ->
      assert services == %{"pg" => %{"port" => 5432}}
      {:ok, %{}}
    end)

    {:ok, build} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)
    assert %Build{status: "ready", warm_tag: "warm-" <> _} = await(build)

    assert_received {:containers, [workspace, pg]}
    assert workspace.image == "img@sha256:5"

    assert %{
             name: "service-pg",
             image: "localhost:5001/orgs/x/images/docker.io/library/postgres@sha256:9",
             env: [%{name: "POSTGRES_HOST_AUTH_METHOD", value: "trust"}]
           } = pg

    assert pg.security_context.capabilities.add == ["CHOWN", "SETUID"]
  end

  @tag :capture_log
  test "a service that stops before the snapshot fails the build, naming it", ctx do
    built("img@sha256:6", @image_runtime)
    substrate_ok()
    expect(Bree.SubstrateMock, :create_actor_template, fn _, _, _ -> {:ok, :ok} end)

    stub(Bree.SubstrateMock, :get_actor, fn _, name ->
      {:ok,
       %{
         name: name,
         state: :crashed,
         crash_message: ~s(while restoring "service-pg" application container: exit status 128)
       }}
    end)

    stub(Bree.RunnerMock, :start_services, fn _, _ -> {:error, %{status: 503, message: "x"}} end)

    {:ok, build} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)
    assert %Build{status: "failed", error: error} = await(build)
    assert error =~ "the service pg stopped before the workspace was snapshotted"
    assert error =~ "services.pg.capabilities"
  end

  test "a build with the same image and runtime reuses the ready one's template and tag", ctx do
    built("img@sha256:1")
    substrate_ok()
    expect(Bree.SubstrateMock, :create_actor_template, fn _, _, _ -> {:ok, :ok} end)
    expect(Bree.RunnerMock, :start_services, fn _, _ -> {:ok, %{}} end)
    git_found()
    expect(Bree.RunnerMock, :exec, fn _, _ -> {:ok, %{"exit_code" => 0}} end)
    {:ok, first} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)
    first = await(first)

    built("img@sha256:1")
    {:ok, second} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)
    assert_receive {:build_event, _, %{event: "reused"}}, 2_000
    second = await(second)

    assert {second.status, second.template, second.warm_tag} ==
             {"ready", first.template, first.warm_tag}
  end

  test "two builds of one image and runtime at once warm it once", ctx do
    test = self()
    built("img@sha256:5")
    built("img@sha256:5")
    substrate_ok()
    expect(Bree.SubstrateMock, :create_actor_template, fn _, _, _ -> {:ok, :ok} end)
    expect(Bree.RunnerMock, :start_services, fn _, _ -> {:ok, %{}} end)

    git_found()

    expect(Bree.RunnerMock, :exec, fn _, _ ->
      send(test, {:warming, self()})

      receive do
        :go -> {:ok, %{"exit_code" => 0}}
      end
    end)

    {:ok, first} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)
    assert_receive {:warming, warmer}, 2_000
    {:ok, second} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)
    second_id = second.id
    refute_receive {:build_event, ^second_id, %{event: "warming"}}, 300

    send(warmer, :go)
    first = await(first)
    assert_receive {:build_event, ^second_id, %{event: "reused"}}, 2_000
    second = await(second)

    assert {first.status, second.status, second.template, second.warm_tag} ==
             {"ready", "ready", first.template, first.warm_tag}
  end

  test "a failing warm command fails the build with its output", ctx do
    built("img@sha256:2")
    substrate_ok()
    expect(Bree.SubstrateMock, :create_actor_template, fn _, _, _ -> {:ok, :ok} end)
    expect(Bree.RunnerMock, :start_services, fn _, _ -> {:ok, %{}} end)

    git_found()

    expect(Bree.RunnerMock, :exec, fn _, _ ->
      {:ok, %{"exit_code" => 3, "output" => "ERROR: relation widgets"}}
    end)

    expect(Bree.SubstrateMock, :delete_actor, fn "bree-acme", "warm-" <> _ -> {:ok, %{}} end)

    {:ok, build} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)

    assert %Build{status: "failed", error: "warm exited with 3:\nERROR: relation widgets"} =
             build = await(build)

    assert {:error, "the demo environment failed to build: warm exited with 3" <> _} =
             Builds.template(build)
  end

  test "an image without git fails the build before its warm command runs", ctx do
    built("img@sha256:3")
    substrate_ok()
    expect(Bree.SubstrateMock, :create_actor_template, fn _, _, _ -> {:ok, :ok} end)
    expect(Bree.RunnerMock, :start_services, fn _, _ -> {:ok, %{}} end)
    git_found(%{"exit_code" => 1, "output" => ""})
    expect(Bree.SubstrateMock, :delete_actor, fn "bree-acme", "warm-" <> _ -> {:ok, %{}} end)

    {:ok, build} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)
    assert %Build{status: "failed", error: error} = await(build)

    assert error ==
             "the environment's image has no git: tasks check out the repository with it; " <>
               "use a base image that includes git or install it in a step"
  end

  test "a build with no warm stage still checks its image for git, in a sandbox it then deletes",
       ctx do
    runtime = Map.put(@runtime, "warm", nil) |> Map.put("services", %{})
    built("img@sha256:4", runtime)
    substrate_ok()
    test = self()
    expect(Bree.SubstrateMock, :create_actor_template, fn _, _, _ -> {:ok, :ok} end)

    stub(Bree.SubstrateMock, :create_actor, fn "bree-acme", "warm-" <> _ = name, _ ->
      {:ok, %{name: name}}
    end)

    git_found(%{"exit_code" => 1, "output" => ""})

    stub(Bree.SubstrateMock, :delete_actor, fn "bree-acme", "warm-" <> _ = name ->
      send(test, {:deleted, name})
      {:ok, %{}}
    end)

    {:ok, build} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)

    assert %Build{status: "failed", error: "the environment's image has no git" <> _} =
             await(build)

    assert_received {:deleted, "warm-" <> _}

    built("img@sha256:5", runtime)
    git_found()
    stub(Bree.SubstrateMock, :create_actor_template, fn _, _, _ -> {:ok, :ok} end)
    {:ok, build} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)
    assert %Build{status: "ready", warm_tag: nil, warm_sandbox: nil} = await(build)
  end

  test "a builder failure fails the build", ctx do
    expect(Bree.BuilderMock, :build, fn _, _, _ ->
      {:ok, %{"event" => "failed", "message" => "step app: exit 1"}}
    end)

    {:ok, build} = Builds.start(ctx.owner, "acme/api", nil, "demo", follow: true)
    assert %Build{status: "failed", error: "step app: exit 1"} = await(build)
  end

  test "only owners build, an environment the repository defines", ctx do
    assert {:error, :not_an_owner} = Builds.start(ctx.member, "acme/api", nil, "demo")
    assert {:error, :not_found} = Builds.start(ctx.owner, "acme/nope", nil, "demo")

    assert {:error, "the repository defines several environments (demo, web); name one"} =
             Builds.start(ctx.owner, "acme/api", nil, nil)

    assert {:error, "the repository defines no environment db; it defines: demo, web"} =
             Builds.start(ctx.owner, "acme/api", nil, "db")
  end
end
