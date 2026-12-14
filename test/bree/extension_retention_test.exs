defmodule Bree.ExtensionRetentionTest do
  use BreeWeb.ConnCase, async: false

  import Ecto.Query
  import Bree.TestExtensions
  import ExUnit.CaptureLog
  alias Bree.{Audit, Events, Extensions, Repo, Scope}

  alias Bree.Extensions.{
    Delivery,
    Deliveries,
    Extension,
    Idle,
    Limits,
    Manifest,
    Router,
    Timer,
    Wait,
    WorkflowInstance
  }

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Bree.Repo.Postgres, {:shared, self()})

    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})

    {ada_user, ada} = Bree.Fixtures.member!(org, "ada", "owner")
    {bob_user, bob} = Bree.Fixtures.member!(org, "bob")
    Repo.put_org(org.id)
    repo = Bree.Fixtures.github!(org, ada)
    Bree.Fixtures.link_github!(ada_user, "ada")
    on_exit(fn -> Bree.Clock.reset() end)

    %{
      org: org,
      ada: ada,
      ada_user: ada_user,
      bob: bob,
      bob_user: bob_user,
      repo: repo,
      scope: Scope.new(org, ada),
      bob_scope: Scope.new(org, bob)
    }
  end

  defp install(ctx, manifest \\ manifest(), handler \\ fn _ -> %{} end) do
    worker(manifest, handler)

    {:ok, version, _new} =
      Extensions.register_url(ctx.scope, "http://worker.test", Extensions.new_worker_secret())

    {:ok, version} = Extensions.approve(ctx.scope, version.id)
    version
  end

  defp github(ctx, event, payload) do
    connection = Repo.get!(Bree.Git.Repository, ctx.repo.id).connection_id
    {:ok, e} = Events.GitHub.record(connection, UUIDv7.generate(), event, payload)
    e
  end

  defp route_and_run(ctx) do
    Router.route(ctx.org.id)

    for a <- Repo.all(WorkflowInstance),
        a.status == "active",
        do: Deliveries.run(ctx.org.id, a.id)

    :ok
  end

  defp run_all(ctx) do
    for a <- Repo.all(WorkflowInstance),
        a.status == "active",
        do: Deliveries.run(ctx.org.id, a.id)

    :ok
  end

  defp instance(key), do: Repo.one(from a in WorkflowInstance, where: a.key == ^key)
  defp extension, do: Repo.one!(from e in Extension, where: e.name == "review-loop")

  defp days(n), do: Bree.Clock.advance(n * 86_400_000)

  defp idle_deliveries,
    do: Repo.all(from d in Delivery, where: d.kind == "idle", order_by: d.position)

  defp audits(action),
    do: Repo.all(from e in Audit.Event, where: e.action == ^action, order_by: e.inserted_at)

  # A manifest whose pull_request type declares `days` of idle expiry.
  defp declaring(days) do
    [instance] = manifest()["workflow_instances"]
    manifest(%{"workflow_instances" => [Map.put(instance, "idle_expiry_days", days)]})
  end

  describe "manifests" do
    test "declare an idle period per type, from 1 to 365 days, shown for approval" do
      assert {:ok, m} = Manifest.parse(declaring(90))
      assert [%{"idle_expiry_days" => 90}] = m["workflow_instances"]
      assert Manifest.idle_expiry(m) == %{"pull_request" => 90}

      assert {"Retention", "keeps idle pull_request workflow instances for 90 days"} in Manifest.approval(
               m
             )

      assert {:ok, plain} = Manifest.parse(manifest())
      refute Map.has_key?(hd(plain["workflow_instances"]), "idle_expiry_days")
      refute Enum.any?(Manifest.approval(plain), &(elem(&1, 0) == "Retention"))

      assert Manifest.new_approval(m, plain) == [
               {"Retention", "keeps idle pull_request workflow instances for 90 days"}
             ]

      assert {:ok, _} = Manifest.parse(declaring(365))
      assert {:ok, _} = Manifest.parse(declaring(1))

      for bad <- [0, 366, 1.5, "30d"] do
        assert {:error, msg} = Manifest.parse(declaring(bad))
        assert msg =~ "idle_expiry_days"
      end
    end
  end

  describe "idle expiry" do
    test "an instance with nothing to wait for gets one final delivery, then is done", ctx do
      install(ctx, manifest(), fn _ -> %{"state" => %{"n" => 1}} end)
      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)
      a = instance("pr:555#1")
      assert a.status == "active"

      days(29)
      Idle.sweep()
      assert idle_deliveries() == []

      days(2)
      Idle.sweep()
      Idle.sweep()
      assert [d] = idle_deliveries()
      assert d.workflow_instance_id == a.id

      run_all(ctx)

      assert_received {:handled, %{"delivery" => %{"kind" => "idle"}, "event" => event}}
      assert event["source"] == "bree"
      assert event["type"] == "workflow_instance.idle"
      assert event["payload"]["idle_days"] == 30
      assert event["payload"]["idle_since"]

      a = Repo.get!(WorkflowInstance, a.id)
      assert a.status == "done"
      assert a.done_at
      assert Repo.get!(Delivery, d.id).status == "done"
      assert [audit] = audits("extension.workflow_instance_expired")
      assert audit.subject_id == a.id

      # Done frees the key; the done instance is deleted by the done retention later.
      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)
      assert Repo.aggregate(WorkflowInstance, :count) == 2

      Idle.sweep()
      assert length(idle_deliveries()) == 1
    end

    test "a handler that sets a timer or a wait on its idle delivery stays alive", ctx do
      install(ctx, manifest(), fn body ->
        case body["delivery"]["kind"] do
          "idle" ->
            at = DateTime.add(Bree.Clock.now(), 3600) |> DateTime.to_iso8601()
            %{"timers" => [%{"name" => "later", "at" => at}]}

          "timer" ->
            %{}

          _ ->
            %{}
        end
      end)

      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)
      days(31)
      Idle.sweep()
      run_all(ctx)

      a = instance("pr:555#1")
      assert a.status == "active"
      assert [%Timer{name: "later"}] = Repo.all(Timer)

      # With its timer set, it isn't idle; once that fires and sets nothing, the clock starts again.
      days(31)
      assert idle_deliveries() |> length() == 1
      Bree.Extensions.Timers.fire_due(ctx.org.id)
      Idle.sweep()
      assert length(idle_deliveries()) == 1
      run_all(ctx)
      assert instance("pr:555#1").status == "active"

      days(31)
      Idle.sweep()
      assert length(idle_deliveries()) == 2
    end

    test "instances with a wait, a timer, a pending delivery, a lease or parked aren't idle",
         ctx do
      install(ctx)
      for n <- 1..6, do: github(ctx, "pull_request", pull_request("opened", n))
      route_and_run(ctx)
      [w, t, p, l, k, uncreated] = for n <- 1..6, do: instance("pr:555##{n}")
      now = Bree.Clock.now()

      Repo.insert!(%Wait{
        org_id: ctx.org.id,
        extension_id: w.extension_id,
        workflow_instance_id: w.id,
        name: "w",
        source: "github",
        type: "pull_request",
        match_path: "number",
        match_value: "1",
        match: %{"number" => 1},
        from_seq: 0
      })

      Deliveries.put_timer(t, "timer", "t", DateTime.add(now, 365, :day), now)

      Router.insert_delivery(p, %{
        kind: "emitted",
        dedupe: "x",
        payload: %{"event" => %{}},
        available_at: DateTime.add(now, 365, :day)
      })

      Repo.update!(Ecto.Changeset.change(l, lease_expires_at: DateTime.add(now, 400, :day)))
      Repo.update!(Ecto.Changeset.change(k, status: "parked", parked_reason: "x"))
      Repo.update!(Ecto.Changeset.change(uncreated, created: false))

      days(31)
      Idle.sweep()
      assert idle_deliveries() |> Enum.map(& &1.workflow_instance_id) == []
    end

    test "a type's declared period wins over the organization's default, which an owner sets",
         ctx do
      install(ctx, declaring(90))
      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)

      {:ok, _} = Extensions.put_settings(ctx.scope, %{"idle_expiry_days" => 5})
      days(31)
      Idle.sweep()
      assert idle_deliveries() == []

      days(60)
      Idle.sweep()
      assert [d] = idle_deliveries()
      assert d.payload["event"]["payload"]["idle_days"] == 90
    end

    test "the organization's default applies to types that declare nothing", ctx do
      install(ctx)
      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)

      {:ok, _} = Extensions.put_settings(ctx.scope, %{"idle_expiry_days" => 5})
      days(4)
      Idle.sweep()
      assert idle_deliveries() == []
      days(2)
      Idle.sweep()
      assert [_] = idle_deliveries()
    end

    test "an event queued behind the idle delivery keeps the instance", ctx do
      install(ctx)
      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)
      days(31)
      Idle.sweep()
      github(ctx, "pull_request_review", pull_request("submitted", 1))
      Router.route(ctx.org.id)
      run_all(ctx)

      a = instance("pr:555#1")
      assert a.status == "active"
      assert Repo.all(from d in Delivery, where: d.status == "pending") == []
      assert audits("extension.workflow_instance_expired") == []
    end

    test "a failing idle delivery is retried, then parks like any other", ctx do
      Application.put_env(
        :bree,
        Bree.Extensions.Deliveries,
        Keyword.put(Application.get_env(:bree, Bree.Extensions.Deliveries), :max_attempts, 2)
      )

      on_exit(fn ->
        Application.put_env(
          :bree,
          Bree.Extensions.Deliveries,
          Keyword.delete(Application.get_env(:bree, Bree.Extensions.Deliveries), :max_attempts)
        )
      end)

      install(ctx, manifest(), fn body ->
        if body["delivery"]["kind"] == "idle", do: {:status, 500, "boom"}, else: %{}
      end)

      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)
      days(31)
      Idle.sweep()

      capture_log(fn -> Deliveries.run(ctx.org.id, instance("pr:555#1").id) end)
      assert_received {:handled, %{"delivery" => %{"kind" => "idle", "id" => id}}}
      assert_received {:handled, %{"delivery" => %{"kind" => "idle", "id" => ^id}}}

      a = instance("pr:555#1")
      assert a.status == "parked"
      assert a.parked_reason =~ "boom"
      Idle.sweep()
      assert length(idle_deliveries()) == 1
    end

    test "concurrent sweeps queue the final delivery once", ctx do
      install(ctx)
      for n <- 1..20, do: github(ctx, "pull_request", pull_request("opened", n))
      route_and_run(ctx)
      days(31)

      1..4
      |> Enum.map(fn _ -> Task.async(fn -> Idle.sweep() end) end)
      |> Enum.each(&Task.await(&1, 30_000))

      ids = Enum.map(idle_deliveries(), & &1.workflow_instance_id)
      assert length(ids) == 20
      assert ids == Enum.uniq(ids)
    end

    test "unparking starts the idle clock again", ctx do
      install(ctx)
      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)
      a = instance("pr:555#1")
      Repo.update!(Ecto.Changeset.change(a, status: "parked", parked_reason: "x"))
      days(40)
      {:ok, _} = Extensions.unpark(ctx.scope, a.id)
      Idle.sweep()
      assert idle_deliveries() == []
    end
  end

  describe "settings" do
    test "only owners change them, within 1 to 365 days, audited", ctx do
      assert Extensions.settings_in_effect(ctx.org.id) == %{idle_expiry_days: 30}

      assert {:error, :not_an_owner} =
               Extensions.put_settings(ctx.bob_scope, %{"idle_expiry_days" => 2})

      assert {:error, %Ecto.Changeset{}} =
               Extensions.put_settings(ctx.scope, %{"idle_expiry_days" => 366})

      assert {:error, %Ecto.Changeset{}} =
               Extensions.put_settings(ctx.scope, %{"idle_expiry_days" => 0})

      {:ok, _} = Extensions.put_settings(ctx.scope, %{"idle_expiry_days" => 60})
      assert Extensions.settings_in_effect(ctx.org.id) == %{idle_expiry_days: 60}
      {:ok, _} = Extensions.put_settings(ctx.scope, %{"idle_expiry_days" => nil})
      assert Extensions.settings_in_effect(ctx.org.id) == %{idle_expiry_days: 30}
      assert [_, _] = audits("extension.settings_changed")
    end
  end

  describe "limits" do
    test "at the ceiling, new instances are refused and owners told once; existing ones go on",
         ctx do
      install(ctx, manifest(), fn _ -> %{"state" => %{"ok" => true}} end)
      {:ok, _} = Limits.put(ctx.scope, "review-loop", %{"max_workflow_instances" => 2})

      log =
        capture_log(fn ->
          for n <- 1..4, do: github(ctx, "pull_request", pull_request("opened", n))
          route_and_run(ctx)
        end)

      assert log =~ "new ones are refused"
      assert instance("pr:555#1")
      assert instance("pr:555#2")
      refute instance("pr:555#3")
      refute instance("pr:555#4")
      assert extension().limit_level == "reached"
      assert [reached] = audits("extension.limit_reached")
      assert reached.data["live"] == 2

      github(ctx, "pull_request_review", pull_request("submitted", 1))
      route_and_run(ctx)
      assert Repo.all(from d in Delivery, where: d.status == "pending") == []

      # Raising the limit lets new instances in again, and the level follows.
      {:ok, _} = Limits.put(ctx.scope, "review-loop", %{"max_workflow_instances" => 100})
      assert extension().limit_level == "ok"
      github(ctx, "pull_request", pull_request("opened", 3))
      route_and_run(ctx)
      assert instance("pr:555#3")
    end

    test "the state ceiling refuses new instances too", ctx do
      install(ctx, manifest(), fn _ ->
        %{"state" => %{"blob" => String.duplicate("x", 200_000)}}
      end)

      Repo.update_all(from(e in Extension), set: [max_state_bytes: 1_048_576])

      capture_log(fn ->
        for n <- 1..7 do
          github(ctx, "pull_request", pull_request("opened", n))
          route_and_run(ctx)
        end
      end)

      assert Repo.aggregate(from(a in WorkflowInstance, where: a.created), :count) == 6
      assert Limits.usage(extension()).state_bytes >= 1_048_576
    end

    test "emit with create is refused at the ceiling with the reason", ctx do
      test = self()

      install(ctx, manifest(), fn body ->
        if body["delivery"]["subscription"] == "review" do
          send(
            test,
            {:emit,
             act(
               body,
               "workflow_instances.emit",
               %{
                 "type" => "pull_request",
                 "key" => "other",
                 "create" => true
               },
               1
             )}
          )
        end

        %{}
      end)

      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)

      capture_log(fn ->
        {:ok, _} = Limits.put(ctx.scope, "review-loop", %{"max_workflow_instances" => 1})
      end)

      github(ctx, "pull_request_review", pull_request("submitted", 1))
      capture_log(fn -> route_and_run(ctx) end)

      assert_received {:emit, {:error, "limited", reason}}
      assert reason =~ "limit of 1"
      refute instance("other")
    end

    test "a schedule's own workflow instance is created at the ceiling", ctx do
      install(ctx)
      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)

      capture_log(fn ->
        Limits.put(ctx.scope, "review-loop", %{"max_workflow_instances" => 1})
      end)

      scheduled =
        manifest(%{
          "schedules" => [
            %{
              "id" => "daily",
              "cron" => "0 9 * * *",
              "workflow_instance_type" => "pull_request",
              "key" => "upkeep"
            }
          ]
        })

      worker(scheduled, fn _ -> %{} end)

      {:ok, v, _} =
        Extensions.register_url(ctx.scope, "http://worker.test", Extensions.new_worker_secret())

      {:ok, _} = Extensions.approve(ctx.scope, v.id)
      assert instance("upkeep")
      assert [%Timer{kind: "schedule"}] = Repo.all(Timer)
    end

    test "owners are warned at 80% once per crossing", ctx do
      install(ctx)
      {:ok, _} = Limits.put(ctx.scope, "review-loop", %{"max_workflow_instances" => 10})
      for n <- 1..7, do: github(ctx, "pull_request", pull_request("opened", n))
      route_and_run(ctx)

      Limits.check()
      assert extension().limit_level == "ok"

      github(ctx, "pull_request", pull_request("opened", 8))
      route_and_run(ctx)

      capture_log(fn ->
        Limits.check()
        Limits.check()
      end)

      assert extension().limit_level == "warning"
      assert [w] = audits("extension.limit_warning")
      assert w.data["reason"] =~ "80%"

      Repo.update_all(from(a in WorkflowInstance, where: a.key in ["pr:555#1", "pr:555#2"]),
        set: [status: "done"]
      )

      capture_log(fn -> Limits.check() end)
      assert extension().limit_level == "ok"

      Repo.update_all(from(a in WorkflowInstance), set: [status: "active"])
      capture_log(fn -> Limits.check() end)
      assert length(audits("extension.limit_warning")) == 2
    end

    test "only owners change them, within bounds, audited; nil restores the default", ctx do
      install(ctx)

      assert {:error, :not_an_owner} =
               Limits.put(ctx.bob_scope, "review-loop", %{"max_workflow_instances" => 5})

      assert {:error, :not_found} =
               Limits.put(ctx.scope, "nope", %{"max_workflow_instances" => 5})

      assert {:error, msg} =
               Limits.put(ctx.scope, "review-loop", %{"max_workflow_instances" => 0})

      assert msg =~ "max_workflow_instances"
      assert {:error, _} = Limits.put(ctx.scope, "review-loop", %{"max_state_bytes" => 10})
      assert {:error, _} = Limits.put(ctx.scope, "review-loop", %{})

      {:ok, e} =
        Limits.put(ctx.scope, "review-loop", %{
          "max_workflow_instances" => 5,
          "max_state_bytes" => 2_000_000
        })

      assert Limits.effective(e) == %{max_workflow_instances: 5, max_state_bytes: 2_000_000}
      {:ok, e} = Limits.put(ctx.scope, "review-loop", %{"max_workflow_instances" => nil})

      assert Limits.effective(e) == %{
               max_workflow_instances: 10_000,
               max_state_bytes: 2_000_000
             }

      assert [_, _] = audits("extension.limits_changed")
    end
  end

  describe "prune" do
    test "marks instances idle longer than asked done, for owners, audited", ctx do
      install(ctx)
      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)
      days(3)
      github(ctx, "pull_request", pull_request("opened", 2))
      route_and_run(ctx)
      a2 = instance("pr:555#2")

      Deliveries.put_timer(
        a2,
        "timer",
        "t",
        DateTime.add(Bree.Clock.now(), 1, :day),
        Bree.Clock.now()
      )

      days(1)

      assert {:error, :not_an_owner} = Idle.prune(ctx.bob_scope, "review-loop", 86_400)
      assert {:error, :not_found} = Idle.prune(ctx.scope, "nope", 86_400)
      assert {:error, _} = Idle.prune(ctx.scope, "review-loop", 60)

      assert {:ok, 0} = Idle.prune(ctx.scope, "review-loop", 10 * 86_400)
      assert {:ok, 1} = Idle.prune(ctx.scope, "review-loop", 2 * 86_400)
      assert instance("pr:555#1").status == "done"
      assert instance("pr:555#2").status == "active"
      assert [audit] = audits("extension.workflow_instances_pruned")
      assert audit.data["count"] == 1
      assert audit.principal_id == ctx.ada.id
      assert idle_deliveries() == []

      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)
      assert Repo.aggregate(from(a in WorkflowInstance, where: a.key == "pr:555#1"), :count) == 2
    end
  end

  describe "usage" do
    test "counts by status, state bytes, the largest and the one idle longest", ctx do
      install(ctx, declaring(90), fn body ->
        n = body["workflow_instance"]["key"] |> String.split("#") |> List.last()
        %{"state" => %{"blob" => String.duplicate("x", String.to_integer(n) * 100)}}
      end)

      for n <- 1..3 do
        github(ctx, "pull_request", pull_request("opened", n))
        route_and_run(ctx)
        days(1)
      end

      Repo.update_all(from(a in WorkflowInstance, where: a.key == "pr:555#3"),
        set: [status: "parked"]
      )

      u = Extensions.usage(extension())
      assert u.workflow_instances == %{"active" => 2, "parked" => 1, "done" => 0}
      assert u.live == 3
      assert u.state_bytes == Repo.one(from a in WorkflowInstance, select: sum(a.state_bytes))
      assert %{key: "pr:555#3"} = u.largest
      assert %{key: "pr:555#1"} = u.oldest_idle
      assert u.level == "ok"
      assert u.limits.max_workflow_instances == 10_000
      assert u.limits.defaults.max_workflow_instances

      assert u.idle_expiry == [
               %{workflow_instance_type: "pull_request", days: 90, declared: true}
             ]

      assert %{extensions: [%{usage: %{live: 3}}]} =
               Bree.Extensions.Feed.snapshot(ctx.org.id, DateTime.add(DateTime.utc_now(), -3600))

      {:ok, %{"extensions" => [listed]}} =
        Bree.Tools.Extensions.ListExtensions.call(%{org: ctx.org, principal: ctx.ada}, %{})

      assert %{
               "workflow_instances" => %{"active" => 2, "parked" => 1},
               "level" => "ok",
               "limits" => %{max_workflow_instances: 10_000},
               "idle_expiry_days" => %{"pull_request" => 90}
             } = listed["holdings"]
    end
  end

  describe "the API" do
    setup do
      api = fn user ->
        build_conn()
        |> put_req_header(
          "authorization",
          "Bearer " <> Bree.Fixtures.token!(user, ~w(read write setup))
        )
        |> put_req_header("bree-org", "acme")
      end

      %{api: api}
    end

    test "extension settings: anyone reads them, an owner changes them", ctx do
      assert %{
               "extension_settings" => %{
                 "idle_expiry_days" => 30,
                 "defaults" => %{"idle_expiry_days" => true}
               }
             } =
               ctx.api.(ctx.bob_user) |> get("/api/v0/extension-settings") |> json_response(200)

      assert ctx.api.(ctx.bob_user)
             |> patch("/api/v0/extension-settings", %{idle_expiry_days: 5})
             |> json_response(403)

      assert ctx.api.(ctx.ada_user)
             |> patch("/api/v0/extension-settings", %{idle_expiry_days: 400})
             |> json_response(422)

      assert %{
               "extension_settings" => %{
                 "idle_expiry_days" => 45,
                 "defaults" => %{"idle_expiry_days" => false}
               }
             } =
               ctx.api.(ctx.ada_user)
               |> patch("/api/v0/extension-settings", %{idle_expiry_days: 45})
               |> json_response(200)
    end

    test "show has limits, usage and idle periods; owners change limits and prune", ctx do
      install(ctx, declaring(90))
      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)

      body = ctx.api.(ctx.bob_user) |> get("/api/v0/extensions/review-loop") |> json_response(200)
      e = body["extension"]

      assert e["limits"] == %{
               "max_workflow_instances" => 10_000,
               "max_state_bytes" => 104_857_600,
               "defaults" => %{"max_workflow_instances" => true, "max_state_bytes" => true}
             }

      assert %{
               "workflow_instances" => %{"active" => 1, "parked" => 0, "done" => 0},
               "live" => 1,
               "level" => "ok",
               "oldest_idle" => %{"key" => "pr:555#1", "idle_since" => _}
             } = e["usage"]

      assert e["idle_expiry"] == [
               %{"workflow_instance_type" => "pull_request", "days" => 90, "declared" => true}
             ]

      assert ctx.api.(ctx.bob_user)
             |> patch("/api/v0/extensions/review-loop/limits", %{max_workflow_instances: 5})
             |> json_response(403)

      assert ctx.api.(ctx.ada_user)
             |> patch("/api/v0/extensions/review-loop/limits", %{max_workflow_instances: -1})
             |> json_response(422)

      assert ctx.api.(ctx.ada_user)
             |> patch("/api/v0/extensions/nope/limits", %{max_workflow_instances: 5})
             |> json_response(404)

      body =
        ctx.api.(ctx.ada_user)
        |> patch("/api/v0/extensions/review-loop/limits", %{
          max_workflow_instances: 5,
          max_state_bytes: nil
        })
        |> json_response(200)

      assert body["extension"]["limits"]["max_workflow_instances"] == 5
      assert body["extension"]["limits"]["defaults"]["max_state_bytes"]

      assert ctx.api.(ctx.bob_user)
             |> post("/api/v0/extensions/review-loop/prune", %{idle_over_seconds: 3600})
             |> json_response(403)

      assert ctx.api.(ctx.ada_user)
             |> post("/api/v0/extensions/review-loop/prune", %{idle_over_seconds: 10})
             |> json_response(422)

      days(2)

      assert %{"pruned" => 1} =
               ctx.api.(ctx.ada_user)
               |> post("/api/v0/extensions/review-loop/prune", %{idle_over_seconds: 86_400})
               |> json_response(200)
    end
  end
end
