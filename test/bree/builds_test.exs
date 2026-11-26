defmodule Bree.BuildsTest do
  use Bree.DataCase, async: false

  import Mox
  alias Bree.{Accounts, Builds, Environments, Fixtures, Repo, Scope}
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
      Accounts.create_organization(%{name: "Acme", slug: "acme", atespace: "bree-acme"})

    {_, owner} = Fixtures.member!(org, "ada", "owner")
    {_, member} = Fixtures.member!(org, "bob", "member")
    owner = Scope.new(org, owner)
    {:ok, env, _} = Repo.with_org(org.id, fn -> Environments.create(owner, "demo") end)
    %{org: org, owner: owner, member: Scope.new(org, member), env: env}
  end

  defp built(image) do
    expect(Bree.BuilderMock, :build, fn _org, %{environment: "demo", tree: @tree}, fun ->
      fun.(%{"event" => "step", "step" => "postgres", "status" => "running"})
      fun.(%{"event" => "step", "step" => "postgres", "status" => "done", "seconds" => 24.1})
      {:ok, %{"event" => "built", "image" => image, "runtime" => @runtime}}
    end)
  end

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

    expect(Bree.RunnerMock, :exec, fn _, %{command: "set -e\npsql -f seed.sql"} ->
      {:ok, %{"exit_code" => 0, "output" => "INSERT 50000", "seconds" => 1.2}}
    end)

    {:ok, build} = Builds.start(ctx.owner, "demo", @tree, follow: true)

    assert %Build{status: "ready", template: "env-" <> _, warm_tag: "warm-" <> _} =
             build = await(build)

    assert build.steps["postgres"]["status"] == "done"

    assert_received {:template, "localhost:5001/orgs/x/environments/demo@sha256:1", caps, limits}
    assert caps == ["NET_BIND_SERVICE", "CHOWN"]
    assert limits.memory_bytes == 2_147_483_648

    env = Environments.get(ctx.org.id, "demo")
    assert env.build_id == build.id
    assert {:ok, {template, tag}} = Environments.template(env)
    assert {template, tag} == {build.template, build.warm_tag}
  end

  test "a build with the same image and runtime reuses the ready one's template and tag", ctx do
    built("img@sha256:1")
    substrate_ok()
    expect(Bree.SubstrateMock, :create_actor_template, fn _, _, _ -> {:ok, :ok} end)
    expect(Bree.RunnerMock, :start_services, fn _, _ -> {:ok, %{}} end)
    expect(Bree.RunnerMock, :exec, fn _, _ -> {:ok, %{"exit_code" => 0}} end)
    {:ok, first} = Builds.start(ctx.owner, "demo", @tree, follow: true)
    first = await(first)

    built("img@sha256:1")
    {:ok, second} = Builds.start(ctx.owner, "demo", @tree, follow: true)
    assert_receive {:build_event, _, %{event: "reused"}}, 2_000
    second = await(second)

    assert {second.status, second.template, second.warm_tag} ==
             {"ready", first.template, first.warm_tag}
  end

  test "a failing warm command fails the build with its output, and the environment keeps its build",
       ctx do
    built("img@sha256:2")
    substrate_ok()
    expect(Bree.SubstrateMock, :create_actor_template, fn _, _, _ -> {:ok, :ok} end)
    expect(Bree.RunnerMock, :start_services, fn _, _ -> {:ok, %{}} end)

    expect(Bree.RunnerMock, :exec, fn _, _ ->
      {:ok, %{"exit_code" => 3, "output" => "ERROR: relation widgets"}}
    end)

    expect(Bree.SubstrateMock, :delete_actor, fn "bree-acme", "warm-" <> _ -> {:ok, %{}} end)

    {:ok, build} = Builds.start(ctx.owner, "demo", @tree, follow: true)

    assert %Build{status: "failed", error: "warm exited with 3:\nERROR: relation widgets"} =
             await(build)

    assert Environments.get(ctx.org.id, "demo").build_id == nil
  end

  test "a builder failure fails the build", ctx do
    expect(Bree.BuilderMock, :build, fn _, _, _ ->
      {:ok, %{"event" => "failed", "message" => "step app: exit 1"}}
    end)

    {:ok, build} = Builds.start(ctx.owner, "demo", @tree, follow: true)
    assert %Build{status: "failed", error: "step app: exit 1"} = await(build)
  end

  test "only owners build, an existing environment, from a tree digest", ctx do
    assert {:error, :not_an_owner} = Builds.start(ctx.member, "demo", @tree)
    assert {:error, :not_found} = Builds.start(ctx.owner, "nope", @tree)
    assert {:error, :invalid_tree} = Builds.start(ctx.owner, "demo", "../x")
  end
end
