defmodule Bree.ExtensionsTest do
  use Bree.DataCase, async: false

  import Bree.TestExtensions
  alias Bree.{Events, Extensions, Repo, Scope}

  alias Bree.Extensions.{
    WorkflowInstance,
    Conditions,
    Deliveries,
    Delivery,
    Journal,
    Manifest,
    Router,
    Timers,
    Wait
  }

  setup do
    {:ok, org} =
      Bree.Fixtures.create_organization(%{name: "Acme", slug: "acme", atespace: "acme"})

    {ada_user, ada} = Bree.Fixtures.member!(org, "ada", "owner")
    {_, _bob} = Bree.Fixtures.member!(org, "bob")
    Repo.put_org(org.id)
    repo = Bree.Fixtures.github!(org, ada)
    Bree.Fixtures.link_github!(ada_user, "ada")
    on_exit(fn -> Bree.Clock.reset() end)
    %{org: org, ada: ada, repo: repo, scope: Scope.new(org, ada)}
  end

  defp install(ctx, manifest \\ manifest(), handler \\ fn _ -> %{} end) do
    worker(manifest, handler)

    {:ok, version, _new} =
      Extensions.register_url(ctx.scope, "http://worker.test", Extensions.new_worker_secret())

    {:ok, version} = Extensions.approve(ctx.scope, version.id)
    version
  end

  defp github(ctx, event, payload, delivery \\ nil) do
    connection = Repo.get!(Bree.Git.Repository, ctx.repo.id).connection_id
    {:ok, e} = Events.GitHub.record(connection, delivery || UUIDv7.generate(), event, payload)
    e
  end

  defp route_and_run(ctx) do
    Router.route(ctx.org.id)

    for a <- Repo.all(WorkflowInstance),
        a.status == "active",
        do: Deliveries.run(ctx.org.id, a.id)

    :ok
  end

  defp instance(key), do: Repo.one(from a in WorkflowInstance, where: a.key == ^key)

  describe "conditions and keys" do
    test "match payload and envelope paths, arrays and every operator" do
      event = %{
        "source" => "github",
        "causation" => %{"extension" => "other", "principal" => %{"member" => true}},
        "payload" => %{
          "action" => "opened",
          "pull_request" => %{"draft" => false, "labels" => [%{"name" => "bree"}], "number" => 4},
          "ref" => "refs/heads/main",
          "check_suite" => %{"pull_requests" => [%{"number" => 1}, %{"number" => 2}]}
        }
      }

      assert Conditions.met?(%{"pull_request.draft" => false}, event)
      assert Conditions.met?(%{"pull_request.labels[].name" => %{"contains" => "bree"}}, event)
      assert Conditions.met?(%{"pull_request.labels[].name" => "bree"}, event)
      refute Conditions.met?(%{"pull_request.labels[].name" => "nope"}, event)
      assert Conditions.met?(%{"action" => %{"in" => ["opened", "reopened"]}}, event)
      assert Conditions.met?(%{"ref" => %{"prefix" => "refs/heads/"}}, event)
      assert Conditions.met?(%{"missing" => %{"exists" => false}}, event)
      assert Conditions.met?(%{"$causation.extension" => %{"not" => "$self"}}, event, "mine")
      refute Conditions.met?(%{"$causation.extension" => %{"not" => "$self"}}, event, "other")
      assert Conditions.met?(%{"$causation.principal.member" => true}, event)

      assert Conditions.keys("pr:{check_suite.pull_requests[].number}", event) == ["pr:1", "pr:2"]
      assert Conditions.keys("pr:{pull_request.number}", event) == ["pr:4"]
      assert Conditions.keys("pr:{nothing.here}", event) == []
    end

    test "refuse anything but the documented operators" do
      assert {:error, _} = Conditions.validate(%{"a" => %{"regex" => "x"}})
      assert {:error, _} = Conditions.validate(%{"a" => %{"in" => [], "not" => 1}})
      assert :ok = Conditions.validate(%{"a.b[].c" => %{"not" => %{"in" => [1, 2]}}})
      assert {:error, _} = Conditions.validate_key("no-path")
    end
  end

  describe "manifests" do
    test "are validated, and permissions described in the core's own words" do
      assert {:ok, m} = Manifest.parse(manifest())
      assert {"GitHub", "read and change pull requests"} in Manifest.describe(m["permissions"])
      assert {"GitHub", "read check runs"} in Manifest.describe(m["permissions"])
      assert {"Repositories", "acme/api"} in Manifest.describe(m["permissions"])

      {:ok, p} =
        Manifest.permissions(%{
          "github" => %{"contents" => "read", "merge" => "write", "issues" => "write"},
          "slack" => %{"post" => ["C0123456"], "listen" => ["C0999999"]}
        })

      label = fn
        "C0123456" -> "#pr-reviews (C0123456)"
        id -> id
      end

      assert Manifest.describe(p, label) == [
               {"GitHub", "read code"},
               {"GitHub", "read and change issues"},
               {"GitHub", "merge pull requests"},
               {"Slack", "post in #pr-reviews (C0123456)"},
               {"Slack", "read every message in C0999999"}
             ]

      assert Manifest.channels(p) == ["C0123456", "C0999999"]

      assert {:error, msg} = Manifest.parse(manifest(%{"name" => "Bad Name"}))
      assert msg =~ "name"

      assert {:error, msg} =
               Manifest.parse(
                 manifest(%{"permissions" => %{"github" => %{"contents" => "write"}}})
               )

      assert msg =~ "contents"
    end

    test "say what a version needs beyond what was approved" do
      {:ok, a} = Manifest.permissions(%{"repositories" => ["acme/api"]})

      {:ok, b} =
        Manifest.permissions(%{
          "repositories" => ["acme/api"],
          "slack" => %{"post" => ["C0123456"]}
        })

      assert Manifest.new_permissions(b, a) == [{"Slack", "post in C0123456"}]
      assert Manifest.new_permissions(a, b) == []
    end
  end

  describe "registration" do
    test "is for owners, and a version goes live only once approved", ctx do
      worker(manifest(), fn _ -> %{} end)
      {_, bob} = {nil, Repo.get_by!(Bree.Accounts.Principal, handle: "bob")}

      assert {:error, :not_an_owner} =
               Extensions.register_url(
                 Scope.new(ctx.org, bob),
                 "http://w.test",
                 Extensions.new_worker_secret()
               )

      {:ok, version, new} =
        Extensions.register_url(ctx.scope, "http://worker.test", Extensions.new_worker_secret())

      assert version.status == "pending"
      assert {"GitHub", "read and change pull requests"} in new

      github(ctx, "pull_request", pull_request("opened", 1))
      Router.route(ctx.org.id)
      assert Repo.all(Delivery) == []

      {:ok, _} = Extensions.approve(ctx.scope, version.id)
      github(ctx, "pull_request", pull_request("opened", 2))
      Router.route(ctx.org.id)
      assert [%Delivery{subscription: "opened"}] = Repo.all(Delivery)
    end
  end

  describe "delivery" do
    test "a starter creates a workflow instance, which keeps its state and gets continuations in order",
         ctx do
      install(ctx, manifest(), fn body ->
        state = body["workflow_instance"]["state"] || %{"seen" => []}
        %{"state" => %{"seen" => state["seen"] ++ [body["delivery"]["subscription"]]}}
      end)

      github(ctx, "pull_request", pull_request("opened", 7))
      github(ctx, "pull_request_review", pull_request("submitted", 7))
      github(ctx, "pull_request_review", pull_request("submitted", 8))
      route_and_run(ctx)

      a = instance("pr:555#7")
      assert a.created
      assert a.state == %{"seen" => ["opened", "review"]}
      assert instance("pr:555#8") == nil

      assert_received {:handled,
                       %{
                         "workflow_instance" => %{"new" => true},
                         "event" => %{"seq" => _, "payload" => _}
                       }}
    end

    test "events from non-members don't start workflow instances; members' and Bree's do", ctx do
      install(ctx)
      github(ctx, "pull_request", pull_request("opened", 1, sender: "stranger"))
      github(ctx, "pull_request", pull_request("opened", 2, sender: "ada"))
      route_and_run(ctx)
      assert instance("pr:555#1") == nil
      assert instance("pr:555#2")
    end

    test "events about repositories an extension wasn't granted don't reach it", ctx do
      install(ctx, manifest(%{"permissions" => %{"repositories" => ["acme/other"]}}))
      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)
      assert Repo.all(Delivery) == []
    end

    test "a declined new workflow instance isn't created", ctx do
      install(ctx, manifest(), fn _ -> %{"decline" => true} end)
      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)
      assert Repo.all(WorkflowInstance) == []
    end

    test "done frees the workflow instance's keys: a later starter makes a new workflow instance",
         ctx do
      install(ctx, manifest(), fn _ -> %{"done" => true} end)
      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)
      first = Repo.one!(WorkflowInstance)
      assert first.status == "done"

      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)
      assert [_, _] = Repo.all(WorkflowInstance)
    end

    test "a result arriving after the lease moved on is discarded", ctx do
      install(ctx, manifest(), fn body ->
        Repo.update_all(
          from(a in WorkflowInstance, where: a.id == ^body["workflow_instance"]["id"]),
          inc: [lease_attempt: 1]
        )

        %{"state" => %{"late" => true}}
      end)

      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)
      a = instance("pr:555#1")
      refute a.state
      assert Repo.one!(Delivery).status == "pending"
    end

    test "failing deliveries are retried, then park the workflow instance until an owner acts",
         ctx do
      Application.put_env(
        :bree,
        Bree.Extensions.Deliveries,
        Keyword.put(Application.get_env(:bree, Bree.Extensions.Deliveries), :max_attempts, 3)
      )

      on_exit(fn ->
        Application.put_env(
          :bree,
          Bree.Extensions.Deliveries,
          Keyword.delete(Application.get_env(:bree, Bree.Extensions.Deliveries), :max_attempts)
        )
      end)

      install(ctx, manifest(), fn body ->
        if body["delivery"]["subscription"] == "opened",
          do: {:status, 500, "boom"},
          else: %{"state" => %{"reviewed" => true}}
      end)

      github(ctx, "pull_request", pull_request("opened", 1))
      Router.route(ctx.org.id)
      a = Repo.one!(WorkflowInstance)
      for _ <- 1..3, do: Deliveries.run(ctx.org.id, a.id)
      a = Repo.get!(WorkflowInstance, a.id)
      assert a.status == "parked"
      assert a.parked_reason =~ "boom"

      github(ctx, "pull_request_review", pull_request("submitted", 1))
      Router.route(ctx.org.id)
      Deliveries.run(ctx.org.id, a.id)
      assert Repo.aggregate(from(d in Delivery, where: d.status == "pending"), :count) == 2

      {:ok, _} = Extensions.unpark(ctx.scope, a.id, skip: true)
      Deliveries.run(ctx.org.id, a.id)
      a = Repo.get!(WorkflowInstance, a.id)
      assert a.status == "active"
      assert a.state == %{"reviewed" => true}
    end
  end

  describe "the activity feed" do
    setup ctx do
      Phoenix.PubSub.subscribe(Bree.PubSub, Bree.Activity.topic(ctx.org.id))
      :ok
    end

    test "follows an event from routing through its delivery, and the snapshot has it", ctx do
      install(ctx, manifest(), fn _ -> %{"state" => %{"ok" => true}} end)
      assert_received {:activity, %{kind: "extension.live", extension: "review-loop"}}

      github(ctx, "pull_request", pull_request("opened", 7))
      route_and_run(ctx)

      assert_received {:activity,
                       %{
                         kind: "extension.event",
                         type: "pull_request",
                         action: "opened",
                         workflow_instances: 1
                       }}

      assert_received {:activity, %{kind: "extension.queued", workflow_instance_key: "pr:555#7"}}

      assert_received {:activity,
                       %{
                         kind: "extension.delivery",
                         phase: "started",
                         workflow_instance_key: "pr:555#7",
                         event: "github pull_request.opened"
                       }}

      assert_received {:activity,
                       %{kind: "extension.delivery", phase: "done", calls: 0, state_changed: true}}

      snap = Bree.Extensions.Feed.snapshot(ctx.org.id, DateTime.add(DateTime.utc_now(), -60))
      assert [%{name: "review-loop", status: "active", pending: []}] = snap.extensions
      assert [%{key: "pr:555#7", status: "active", busy: false}] = snap.workflow_instances
      assert [%{status: "done", type: "pull_request", action: "opened"}] = snap.deliveries
    end

    test "shows retries, parking and an owner unparking", ctx do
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
        {:ok, _} = act(body, "log", %{"level" => "info", "message" => "trying"})
        {:status, 500, "boom"}
      end)

      github(ctx, "pull_request", pull_request("opened", 1))
      Router.route(ctx.org.id)
      a = Repo.one!(WorkflowInstance)
      Deliveries.run(ctx.org.id, a.id)

      # Each call says which attempt of its delivery made it.
      assert_received {:activity, %{kind: "extension.call", action: "log", attempt: 1}}
      assert_received {:activity, %{kind: "extension.delivery", phase: "retry", error: error}}
      assert error =~ "boom"
      assert_received {:activity, %{kind: "extension.call", action: "log", attempt: 2}}

      snap = Bree.Extensions.Feed.snapshot(ctx.org.id, DateTime.add(DateTime.utc_now(), -60))

      assert [%{status: "pending", attempts: 2, next_at: %DateTime{}, error: "" <> _}] =
               snap.deliveries

      assert_received {:activity,
                       %{kind: "extension.lifecycle", action: "workflow_instance_parked"}}

      assert_received {:activity, %{kind: "extension.delivery", phase: "parked"}}

      {:ok, _} = Extensions.unpark(ctx.scope, a.id, skip: true)

      assert_received {:activity,
                       %{
                         kind: "extension.lifecycle",
                         action: "workflow_instance_unparked",
                         workflow_instance_key: "pr:555#1"
                       }}
    end
  end

  describe "waits and timers" do
    test "a wait is met by a later event, including one that arrived while its handler ran",
         ctx do
      install(ctx, manifest(), fn body ->
        case body["delivery"] do
          %{"kind" => "event", "subscription" => "opened"} ->
            # An event the wait is for arrives before the handler answers.
            github(ctx, "check_suite", %{
              "action" => "completed",
              "check_suite" => %{"head_sha" => "abc", "conclusion" => "success"},
              "repository" => %{"id" => 555},
              "sender" => %{"login" => "ada", "type" => "User"}
            })

            Router.route(ctx.org.id)

            %{
              "state" => %{"step" => "waiting"},
              "waits" => [
                %{
                  "name" => "ci",
                  "source" => "github",
                  "type" => "check_suite",
                  "actions" => ["completed"],
                  "match" => %{"check_suite.head_sha" => "abc"},
                  "deadline" => "2099-01-01T00:00:00Z"
                }
              ]
            }

          %{"kind" => "wait", "wait" => "ci"} ->
            %{
              "state" => %{
                "step" => "ci passed: " <> body["event"]["payload"]["check_suite"]["conclusion"]
              }
            }
        end
      end)

      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)

      assert instance("pr:555#1").state == %{"step" => "ci passed: success"}
      assert Repo.all(Wait) == []
      assert Repo.all(Bree.Extensions.Timer) == []
    end

    test "a wait whose deadline passes first expires, exactly once", ctx do
      install(ctx, manifest(), fn body ->
        case body["delivery"]["kind"] do
          "event" ->
            at = DateTime.add(Bree.Clock.now(), 3600) |> DateTime.to_iso8601()

            %{
              "waits" => [
                %{
                  "name" => "ci",
                  "source" => "github",
                  "type" => "check_suite",
                  "match" => %{"check_suite.head_sha" => "zzz"},
                  "deadline" => at
                }
              ]
            }

          "wait_expired" ->
            %{"state" => %{"expired" => body["event"]["payload"]["wait"]}}
        end
      end)

      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)
      assert [%Wait{}] = Repo.all(Wait)

      assert Timers.fire_due(ctx.org.id) == 0
      Bree.Clock.advance(3_601_000)
      assert Timers.fire_due(ctx.org.id) == 1
      route_and_run(ctx)
      assert instance("pr:555#1").state == %{"expired" => "ci"}

      github(ctx, "check_suite", %{
        "action" => "completed",
        "check_suite" => %{"head_sha" => "zzz"},
        "repository" => %{"id" => 555}
      })

      route_and_run(ctx)
      assert Repo.aggregate(Delivery, :count) == 2
    end

    test "timers fire when their time comes, and can be replaced", ctx do
      install(ctx, manifest(), fn body ->
        case body["delivery"]["kind"] do
          "event" ->
            at = DateTime.add(Bree.Clock.now(), 60) |> DateTime.to_iso8601()
            %{"timers" => [%{"name" => "nudge", "at" => at}]}

          "timer" ->
            %{"state" => %{"nudged" => body["delivery"]["timer"]}}
        end
      end)

      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)
      Bree.Clock.advance(61_000)
      assert Timers.fire_due(ctx.org.id) == 1
      route_and_run(ctx)
      assert instance("pr:555#1").state == %{"nudged" => "nudge"}
    end
  end

  describe "actions" do
    test "an effect is journaled: a retried handler gets the recorded answer and doesn't act twice",
         ctx do
      manifest =
        manifest(%{
          "workflow_instances" => [
            hd(manifest()["workflow_instances"]),
            %{"type" => "audit", "subscriptions" => []}
          ]
        })

      attempts = :counters.new(1, [])

      install(ctx, manifest, fn body ->
        case body["workflow_instance"]["type"] do
          "pull_request" ->
            :counters.add(attempts, 1, 1)

            {:ok, _} =
              act(
                body,
                "workflow_instances.emit",
                %{"type" => "audit", "key" => "log", "create" => true, "payload" => %{"pr" => 1}},
                1
              )

            if :counters.get(attempts, 1) == 1,
              do: {:status, 500, "crash after the effect"},
              else: %{}

          "audit" ->
            %{"state" => %{"got" => body["event"]["payload"]["payload"]}}
        end
      end)

      github(ctx, "pull_request", pull_request("opened", 1))
      Router.route(ctx.org.id)
      pr = instance("pr:555#1")
      Deliveries.run(ctx.org.id, pr.id)
      Deliveries.run(ctx.org.id, pr.id)
      audit = instance("log")
      Deliveries.run(ctx.org.id, audit.id)

      assert :counters.get(attempts, 1) == 2
      assert Repo.aggregate(from(d in Delivery, where: d.kind == "emitted"), :count) == 1
      assert instance("log").state == %{"got" => %{"pr" => 1}}

      [call] =
        Journal.calls(Repo.one!(from d in Delivery, where: d.workflow_instance_id == ^pr.id).id)

      assert call.action == "workflow_instances.emit" and call.status == "done"
    end

    test "a different call at a journaled position is refused as nondeterministic", ctx do
      attempts = :counters.new(1, [])

      install(
        ctx,
        manifest(%{
          "workflow_instances" => [
            hd(manifest()["workflow_instances"]),
            %{"type" => "audit", "subscriptions" => []}
          ]
        }),
        fn body ->
          if body["workflow_instance"]["type"] == "pull_request" do
            :counters.add(attempts, 1, 1)
            n = :counters.get(attempts, 1)

            result =
              act(
                body,
                "workflow_instances.emit",
                %{"type" => "audit", "key" => "k#{n}", "create" => true},
                1
              )

            send(test_pid(), {:result, n, result})
            if n == 1, do: {:status, 500, "crash"}, else: %{}
          else
            %{}
          end
        end
      )

      github(ctx, "pull_request", pull_request("opened", 1))
      Router.route(ctx.org.id)
      pr = instance("pr:555#1")
      Deliveries.run(ctx.org.id, pr.id)
      Deliveries.run(ctx.org.id, pr.id)
      assert_received {:result, 2, {:error, "nondeterministic", _}}
    end

    test "a stale token is refused", ctx do
      install(ctx, manifest(), fn body ->
        send(test_pid(), {:token, body["delivery"]["token"]})
        %{}
      end)

      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)
      assert_received {:token, token}
      assert {:error, :stale} = Bree.Extensions.Actions.authenticate(token)
    end

    test "keys.claim adds a key, catches up on routed events, and refuses another workflow instance's key",
         ctx do
      install(ctx, manifest(), fn body ->
        case {body["workflow_instance"]["key"], body["delivery"]["subscription"]} do
          {"pr:555#1", "opened"} ->
            # PR 2's review was routed before this claim: it's still delivered.
            github(ctx, "pull_request_review", pull_request("submitted", 2))
            Router.route(ctx.org.id)
            {:ok, _} = act(body, "keys.claim", %{"key" => "pr:555#2"}, 1)
            assert {:error, "conflict", _} = act(body, "keys.claim", %{"key" => "pr:555#3"}, 2)
            %{"state" => %{"keys" => 2}}

          {"pr:555#1", "review"} ->
            %{"state" => %{"reviewed_via_claim" => body["event"]["payload"]["number"]}}

          {"pr:555#3", _} ->
            %{}
        end
      end)

      github(ctx, "pull_request", pull_request("opened", 3))
      route_and_run(ctx)
      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)
      route_and_run(ctx)
      assert instance("pr:555#1").state == %{"reviewed_via_claim" => 2}
    end
  end

  describe "slack" do
    setup ctx do
      test = self()

      Req.Test.stub(Bree.Slack.API, fn conn ->
        method = conn.request_path |> String.split("/") |> List.last()
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        params =
          if String.starts_with?(body, "{"), do: Jason.decode!(body), else: URI.decode_query(body)

        send(test, {:slack, method, params})

        Req.Test.json(
          conn,
          case method do
            "oauth.v2.access" ->
              %{
                ok: true,
                access_token: "xoxb-1",
                refresh_token: "xoxe-1",
                expires_in: 43_200,
                bot_user_id: "UBREE",
                app_id: "A1",
                team: %{id: "T0TEAM", name: "Acme Slack"},
                is_enterprise_install: false
              }

            "chat.postMessage" ->
              channel = if params["channel"] =~ ~r/^U/, do: "D0DIRECT", else: params["channel"]
              %{ok: true, channel: channel, ts: "999.#{System.unique_integer([:positive])}"}

            _ ->
              %{ok: true}
          end
        )
      end)

      Repo.system(fn ->
        Repo.insert!(%Bree.Slack.App{
          app_id: "A1",
          client_id: "1.2",
          name: "Bree",
          created_by_id: ctx.ada.user_id
        })
      end)

      Bree.InstanceSecrets.put("slack.client_secret", "client-secret", nil)

      {:ok, connection} =
        Bree.Slack.install(ctx.scope, "code", "https://bree.test/slack/installed")

      %{connection: connection}
    end

    test "an extension posts in granted channels, and replies in threads it owns or started anywhere",
         ctx do
      install(
        ctx,
        manifest(%{
          "permissions" => %{
            "repositories" => ["acme/api"],
            "slack" => %{"post" => ["C0POST"], "dm" => true}
          }
        }),
        fn body ->
          {:ok, dm} = act(body, "slack.dm", %{"slack_user" => "UADA", "text" => "hi"}, 1)

          started =
            act(body, "slack.post", %{"thread" => dm, "text" => "in my own thread"}, 2)

          owned =
            act(
              body,
              "slack.post",
              %{"thread" => %{"channel" => "C0OWNED", "ts" => "1.1"}, "text" => "owned"},
              3
            )

          foreign =
            act(
              body,
              "slack.post",
              %{"thread" => %{"channel" => "C0OTHER", "ts" => "2.2"}, "text" => "no"},
              4
            )

          channel = act(body, "slack.post", %{"channel" => "C0OTHER", "text" => "no"}, 5)
          granted = act(body, "slack.post", %{"channel" => "C0POST", "text" => "yes"}, 6)
          send(test_pid(), {:results, started, owned, foreign, channel, granted})
          %{}
        end
      )

      github(ctx, "pull_request", pull_request("opened", 1))
      Router.route(ctx.org.id)
      pr = instance("pr:555#1")
      extension = Repo.one!(Bree.Extensions.Extension)

      Bree.Extensions.Actions.Origins.insert(%{
        org_id: ctx.org.id,
        extension_id: extension.id,
        workflow_instance_id: pr.id,
        kind: "slack_thread",
        ref: "T0TEAM:C0OWNED:1.1"
      })

      Deliveries.run(ctx.org.id, pr.id)

      assert_received {:results, started, owned, foreign, channel, granted}
      assert {:ok, %{"channel" => "D0DIRECT"}} = started
      assert {:ok, %{"channel" => "C0OWNED"}} = owned
      assert {:error, "denied", msg} = foreign
      assert msg =~ "doesn't own that thread"
      assert {:error, "denied", _} = channel
      assert {:ok, %{"channel" => "C0POST"}} = granted
    end

    test "a delivery in flight during an upgrade acts with the version it was sent to", ctx do
      granted = fn post ->
        manifest(%{
          "permissions" => %{"repositories" => ["acme/api"], "slack" => %{"post" => post}}
        })
      end

      v1 =
        install(ctx, granted.(["C0POST"]), fn body ->
          if body["delivery"]["subscription"] == "opened" do
            {:ok, m2} = Manifest.parse(granted.([]))
            id = UUIDv7.generate()
            secret = Extensions.new_worker_secret()

            v2 =
              Repo.insert!(%Bree.Extensions.Version{
                id: id,
                worker_secret: Bree.Secrets.seal(ctx.org.id, "extension_worker:" <> id, secret),
                org_id: ctx.org.id,
                extension_id: Repo.one!(Bree.Extensions.Extension).id,
                digest: "url:narrower",
                origin: "url",
                worker_url: "http://worker.test",
                manifest: m2,
                permissions: m2["permissions"],
                status: "pending"
              })

            {:ok, _} = Extensions.approve(ctx.scope, v2.id)
            {:ok, check} = Bree.Extensions.Actions.authenticate(body["delivery"]["token"])
            send(test_pid(), {:checked_with, check.version.id})
          end

          result = act(body, "slack.post", %{"channel" => "C0POST", "text" => "hi"}, 1)
          send(test_pid(), {:posted, body["delivery"]["subscription"], result})
          %{}
        end)

      github(ctx, "pull_request", pull_request("opened", 1))
      route_and_run(ctx)
      v1_id = v1.id
      assert_received {:checked_with, ^v1_id}
      assert_received {:posted, "opened", {:ok, %{"channel" => "C0POST"}}}

      github(ctx, "pull_request_review", pull_request("submitted", 1))
      route_and_run(ctx)
      assert_received {:posted, "review", {:error, "denied", _}}
    end

    test "another extension's thread still needs the channel granted", ctx do
      install(
        ctx,
        manifest(%{
          "permissions" => %{"repositories" => ["acme/api"], "slack" => %{"post" => []}}
        }),
        fn body ->
          send(
            test_pid(),
            {:result,
             act(
               body,
               "slack.post",
               %{"thread" => %{"channel" => "C0OWNED", "ts" => "1.1"}, "text" => "x"},
               1
             )}
          )

          %{}
        end
      )

      github(ctx, "pull_request", pull_request("opened", 1))
      Router.route(ctx.org.id)
      pr = instance("pr:555#1")

      other =
        Repo.insert!(%Bree.Extensions.Extension{
          org_id: ctx.org.id,
          name: "someone-else",
          principal_id: ctx.ada.id
        })

      Bree.Extensions.Actions.Origins.insert(%{
        org_id: ctx.org.id,
        extension_id: other.id,
        workflow_instance_id: pr.id,
        kind: "slack_thread",
        ref: "T0TEAM:C0OWNED:1.1"
      })

      Deliveries.run(ctx.org.id, pr.id)
      assert_received {:result, {:error, "denied", _}}
    end
  end

  describe "connectors" do
    defp linear_manifest do
      manifest(%{
        "name" => "linear-flow",
        "workflow_instances" => [
          %{
            "type" => "issue",
            "subscriptions" => [
              %{
                "id" => "connector.linear.Issue",
                "source" => "connector",
                "type" => "Issue",
                "where" => %{"$connector" => "linear", "data.labels[].name" => "bree"},
                "key" => "linear:{data.id}",
                "start" => true,
                "non_members" => true
              }
            ]
          }
        ],
        "connectors" => [
          %{
            "name" => "linear",
            "secret" => "linear-webhook",
            "verify" => %{
              "algorithm" => "sha256",
              "encoding" => "hex",
              "header" => "Linear-Signature"
            },
            "delivery_id" => %{"header" => "linear-delivery"},
            "type" => %{"path" => "type"},
            "action" => %{"path" => "action"}
          }
        ],
        "permissions" => %{"secrets" => [%{"name" => "linear-webhook", "hosts" => []}]}
      })
    end

    defp signed(body, secret),
      do: :crypto.mac(:hmac, :sha256, secret, body) |> Base.encode16(case: :lower)

    test "a verified request becomes an event its extension's subscription sees, once", ctx do
      {:ok, _} = Bree.Secrets.put(ctx.scope, "linear-webhook", "secret", "whsec-linear-test")

      install(ctx, linear_manifest(), fn body ->
        %{
          "state" => %{
            "title" => body["event"]["payload"]["data"]["title"],
            "connector" => body["event"]["connector"]
          }
        }
      end)

      alias Bree.Extensions.Connectors

      body =
        Jason.encode!(%{
          "type" => "Issue",
          "action" => "update",
          "data" => %{"id" => "ENG-1", "title" => "Fix it", "labels" => [%{"name" => "bree"}]}
        })

      headers = [
        {"linear-signature", signed(body, "whsec-linear-test")},
        {"linear-delivery", "d-1"}
      ]

      assert {:error, :bad_signature} =
               Connectors.receive(
                 "acme",
                 "linear-flow",
                 "linear",
                 [{"linear-signature", "00"}, {"linear-delivery", "d-0"}],
                 body
               )

      assert {:error, :not_found} =
               Connectors.receive("acme", "linear-flow", "other", headers, body)

      assert :ok = Connectors.receive("acme", "linear-flow", "linear", headers, body)
      assert :duplicate = Connectors.receive("acme", "linear-flow", "linear", headers, body)
      route_and_run(ctx)

      assert instance("linear:ENG-1").state == %{"title" => "Fix it", "connector" => "linear"}

      assert [%{type: "Issue", action: "update", source: "connector"}] =
               Repo.all(Bree.Events.Event)
    end
  end

  describe "budgets" do
    test "concurrent starts can't take more slots than the limit", ctx do
      install(ctx)
      ext = Repo.one!(Bree.Extensions.Extension)
      github(ctx, "pull_request", pull_request("opened", 1))
      Router.route(ctx.org.id)
      instance = Repo.one!(WorkflowInstance)

      act_ctx = %Bree.Extensions.Actions.Context{
        org_id: ctx.org.id,
        extension: ext,
        instance: instance,
        hops: 0,
        event_id: nil
      }

      parent = self()

      results =
        for _ <- 1..8 do
          Task.async(fn ->
            Ecto.Adapters.SQL.Sandbox.allow(Bree.Repo.Postgres, parent, self())
            Repo.put_org(ctx.org.id)
            Bree.Extensions.Budget.take(act_ctx, "tasks", 2, fn -> 0 end)
          end)
        end
        |> Task.await_many()

      assert Enum.count(results, &match?({:ok, _}, &1)) == 2
      assert Enum.count(results, &(&1 == :limited)) == 6
      {:ok, ref} = Enum.find(results, &match?({:ok, _}, &1))
      Bree.Extensions.Budget.free(act_ctx, "tasks", ref)
      assert {:ok, _} = Bree.Extensions.Budget.take(act_ctx, "tasks", 2, fn -> 0 end)
    end
  end
end
