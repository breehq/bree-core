defmodule Bree.EnvironmentsTest do
  use Bree.DataCase, async: false

  import Mox
  alias Bree.{Accounts, Environments, Fixtures, Repo, Scope}
  alias Bree.Environments.Environment
  alias Bree.Runtimes.Provisioner

  setup :set_mox_global

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, {:shared, self()})

    {:ok, org} =
      Accounts.create_organization(%{name: "Acme", slug: "acme", atespace: "bree-acme"})

    {_, owner} = Fixtures.member!(org, "ada", "owner")
    {_, member} = Fixtures.member!(org, "bob", "member")
    Repo.put_org(org.id)
    %{org: org, owner: Scope.new(org, owner), member: Scope.new(org, member)}
  end

  test "owners create environments; a second create changes nothing", ctx do
    assert {:error, :not_an_owner} = Environments.create(ctx.member, "web")

    assert {:ok, %Environment{name: "web", status: "provisioning"}, :created} =
             Environments.create(ctx.owner, "web")

    assert {:ok, _, :unchanged} = Environments.create(ctx.owner, "web")
    assert {:error, %Ecto.Changeset{}} = Environments.create(ctx.owner, "Not OK")
  end

  test "a task's environment: the one named, or the only one", ctx do
    assert {:error, "the organization has no environments" <> _} =
             Environments.for_task(ctx.org.id, nil)

    {:ok, web, _} = Environments.create(ctx.owner, "web")
    assert {:ok, ^web} = Environments.for_task(ctx.org.id, nil)

    {:ok, api, _} = Environments.create(ctx.owner, "api")

    assert {:error, "the organization has several environments (api, web); name one"} =
             Environments.for_task(ctx.org.id, nil)

    assert {:ok, ^api} = Environments.for_task(ctx.org.id, "api")

    assert {:error, "no environment named db; the organization has: api, web"} =
             Environments.for_task(ctx.org.id, "db")
  end

  test "an environment's template is built like the front runtime's, and shared by spec", ctx do
    {:ok, env, _} = Environments.create(ctx.owner, "web")
    {:ok, spec} = Bree.Runtimes.Spec.current()

    stub(Bree.SubstrateMock, :create_atespace, fn "bree-acme" -> {:ok, :ok} end)

    expect(Bree.SubstrateMock, :create_actor_template, fn "bree-acme", name, _ ->
      name == spec.name && {:ok, :ok}
    end)

    stub(Bree.SubstrateMock, :get_actor_template, fn _, _ ->
      {:ok, %{golden_tag: "g", error: nil}}
    end)

    assert {:wait, "the web environment is still being set up"} = Environments.template(env)

    {:ok, pid} =
      Provisioner.start(%{
        org: ctx.org,
        owner: Environments,
        id: env.id,
        label: "environment web"
      })

    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000

    env = Environments.get(ctx.org.id, "web")
    assert %Environment{status: "ready", template: template} = env
    assert template == spec.name
    assert {:ok, ^template} = Environments.template(env)
    assert Environments.needing_work(spec.digest) == []
  end

  test "a failed environment says why, and owners can retry it", ctx do
    {:ok, env, _} = Environments.create(ctx.owner, "web")
    Environments.mark_failed(ctx.org.id, env.id, "image pull failed")
    env = Environments.get(ctx.org.id, "web")

    assert {:error, "the web environment couldn't be set up: image pull failed"} =
             Environments.template(env)

    assert {:error, :not_an_owner} = Environments.retry(ctx.member, "web")

    assert {:ok, %Environment{status: "provisioning", error: nil}} =
             Environments.retry(ctx.owner, "web")
  end

  test "a new organization gets a default environment" do
    code = Bree.Auth.SetupCodes.issue()
    {:ok, auth, _} = Bree.Auth.DeviceFlow.start(%{"client_label" => "t", "setup_code" => code})

    {:ok, user, _} =
      Bree.People.sign_in(
        %{provider: "github", subject: "1", login: "ada", name: nil, emails: ["ada@new.test"]},
        setup_code_id: auth.setup_code_id
      )

    {:ok, _} = Bree.Auth.DeviceFlow.approve(auth, user)
    {:ok, org, :created} = Bree.Organizations.create(user, %{"name" => "New", "slug" => "new"})
    assert [%Environment{name: "default", status: "provisioning"}] = Environments.list(org.id)
    assert Repo.with_org(org.id, fn -> Repo.get(Bree.Runtimes.Runtime, org.id) end)
  end
end
