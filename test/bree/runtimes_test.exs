defmodule Bree.RuntimesTest do
  use Bree.DataCase, async: false

  import Mox
  alias Bree.{Accounts, Repo, Runtimes}
  alias Bree.Runtimes.{Provisioner, Runtime, Spec}

  setup :set_mox_global

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, {:shared, self()})

    {:ok, org} =
      Accounts.create_organization(%{name: "Acme", slug: "acme", atespace: "bree-acme"})

    {:ok, spec} = Spec.current()
    %{org: org, spec: spec}
  end

  defp provision(org) do
    {:ok, pid} =
      Provisioner.start(%{org: org, owner: Runtimes, id: org.id, label: "front runtime"})

    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
    Runtimes.get(org.id)
  end

  test "creates the atespace and the template, then waits for its golden snapshot", %{
    org: org,
    spec: spec
  } do
    test = self()
    expect(Bree.SubstrateMock, :create_atespace, fn "bree-acme" -> {:ok, :ok} end)

    expect(Bree.SubstrateMock, :create_actor_template, fn "bree-acme",
                                                          name,
                                                          %Substrate.Ateapi.V1.ActorTemplate{} = t ->
      send(test, {:template, name, t})
      {:ok, :ok}
    end)

    expect(Bree.SubstrateMock, :get_actor_template, fn _, _ ->
      {:ok, %{golden_tag: nil, error: nil}}
    end)

    expect(Bree.SubstrateMock, :get_actor_template, fn _, _ ->
      {:ok, %{golden_tag: "golden", error: nil}}
    end)

    {:ok, %Runtime{status: "provisioning"}} = Runtimes.ensure(org)
    assert {:wait, _} = Runtimes.for_agent(org)

    runtime = provision(org)
    assert_received {:template, name, template}
    assert name == spec.name and name =~ ~r/^sandbox-[0-9a-f]{12}$/
    assert [%{image: "registry.test/bree-sandbox@sha256:0000"}] = template.containers
    assert %Runtime{status: "ready", template: ^name, spec_digest: digest} = runtime
    assert digest == spec.digest
    assert {:ok, ^name} = Runtimes.for_agent(org)
    assert Runtimes.needing_work(spec.digest) == []
  end

  test "a template that fails to build fails the runtime, saying why", %{org: org} do
    stub(Bree.SubstrateMock, :create_atespace, fn _ -> {:ok, :ok} end)
    stub(Bree.SubstrateMock, :create_actor_template, fn _, _, _ -> {:ok, :ok} end)

    stub(Bree.SubstrateMock, :get_actor_template, fn _, _ ->
      {:ok, %{golden_tag: nil, error: "image pull failed"}}
    end)

    Runtimes.ensure(org)

    assert %Runtime{
             status: "failed",
             error: "the sandbox template failed to build: image pull failed"
           } = provision(org)

    assert {:error, "the organization's runtime couldn't be set up: " <> _} =
             Runtimes.for_agent(org)
  end

  test "a new spec builds a new template while the old one keeps serving", %{org: org, spec: spec} do
    Repo.with_org(org.id, fn ->
      Repo.insert!(%Runtime{
        org_id: org.id,
        status: "ready",
        template: "sandbox-old",
        spec_digest: "old"
      })
    end)

    assert [%{id: id}] = Runtimes.needing_work(spec.digest)
    assert id == org.id

    stub(Bree.SubstrateMock, :create_atespace, fn _ ->
      {:error, Bree.Substrate.Error.new(:unavailable, "down")}
    end)

    assert %Runtime{status: "ready", template: "sandbox-old", error: "down"} = provision(org)
    assert {:ok, "sandbox-old"} = Runtimes.for_agent(org)
  end

  test "an unreadable spec fails the runtime loudly", %{org: org} do
    previous = Application.get_env(:bree, Bree.Runtimes)

    Application.put_env(
      :bree,
      Bree.Runtimes,
      Keyword.put(previous, :spec_file, "/nonexistent.json")
    )

    on_exit(fn -> Application.put_env(:bree, Bree.Runtimes, previous) end)

    assert {:error, "the sandbox spec /nonexistent.json can't be read" <> _} =
             Runtimes.ensure(org)

    assert %Runtime{status: "failed"} = Runtimes.get(org.id)
  end
end
