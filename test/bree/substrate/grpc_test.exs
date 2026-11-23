defmodule Bree.Substrate.GRPCTest do
  # Talks to the dev cluster: `bin/dev core` in the home repo, then `mix test --only substrate`.
  # BREE_DEV_TEMPLATE overrides the template read from <home>/substrate/.dev-template.
  use ExUnit.Case, async: false

  alias Bree.Substrate.{Actor, EgressPolicy, Error}
  alias Bree.Substrate.GRPC, as: Client

  @moduletag :substrate
  @moduletag timeout: 600_000
  @atespace "bree-dev"

  setup do
    start_supervised!(Client)
    assert :ok = Client.await_ready(15_000)

    name = "core-it-#{System.unique_integer([:positive])}-#{:rand.uniform(99_999)}"

    on_exit(fn ->
      pid =
        case Client.start_link([]) do
          {:ok, pid} -> pid
          {:error, {:already_started, _}} -> nil
        end

      :ok = Client.await_ready(15_000)

      case Client.delete_actor(@atespace, name) do
        {:ok, _} -> :ok
        {:error, %Error{code: :not_found}} -> :ok
      end

      if pid, do: GenServer.stop(pid)
    end)

    %{name: name, template: template()}
  end

  test "an actor's lifecycle and egress policy", %{name: name, template: template} do
    assert {:ok, %Actor{name: ^name, atespace: @atespace, uid: uid} = created} =
             Client.create_actor(@atespace, name, template)

    assert uid != ""
    assert created.template == "#{@atespace}/#{template}"

    assert {:ok, %Actor{name: ^name, uid: ^uid, state: state}} = Client.get_actor(@atespace, name)
    assert state in [:suspended, :resuming, :running]

    rules = [
      %{
        https: %{
          hostnames: ["httpbin.org"],
          ports: [443],
          effects: %{
            replace_headers: [
              %{
                header: "Authorization",
                prefix: "Bearer ",
                credential_uri: "ate-secret://k8s.io/default/bree-dev-secrets/httpbin-probe/token"
              }
            ]
          }
        }
      },
      %{
        http: %{
          hostnames: ["core.bree-dev.svc"],
          ports: [4100],
          effects: %{
            replace_headers: [
              %{
                header: "Authorization",
                prefix: "Bearer ",
                actor_jwt: %{audiences: ["core.bree-dev.svc"], expiration_seconds: 600}
              }
            ]
          }
        }
      }
    ]

    assert {:ok, %EgressPolicy{rules: ^rules, version: v1}} =
             Client.put_egress_policy(@atespace, name, rules)

    narrowed = Enum.take(rules, 1)

    assert {:ok, %EgressPolicy{rules: ^narrowed, version: v2}} =
             Client.put_egress_policy(@atespace, name, narrowed)

    assert v2 > v1

    assert {:ok, %Actor{state: :suspended}} = Client.suspend_actor(@atespace, name, :sync)

    assert {:ok, %Actor{name: ^name}} = Client.delete_actor(@atespace, name)
  end

  test "errors carry the gRPC status" do
    assert {:error, %Error{code: :not_found, status: 5}} =
             Client.get_actor(@atespace, "core-it-does-not-exist")
  end

  defp template do
    System.get_env("BREE_DEV_TEMPLATE") ||
      "../substrate/.dev-template" |> Path.expand(File.cwd!()) |> File.read!() |> String.trim()
  end
end
