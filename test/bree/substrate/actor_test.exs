defmodule Bree.Substrate.ActorTest do
  use ExUnit.Case, async: true

  alias Bree.Substrate.{Actor, Error}
  alias Substrate.Ateapi.V1, as: Api

  test "maps every proto state" do
    assert Actor.state(:ACTOR_STATE_UNSPECIFIED) == :unspecified
    assert Actor.state(:ACTOR_STATE_RESUMING) == :resuming
    assert Actor.state(:ACTOR_STATE_RUNNING) == :running
    assert Actor.state(:ACTOR_STATE_SUSPENDING) == :suspending
    assert Actor.state(:ACTOR_STATE_SUSPENDED) == :suspended
    assert Actor.state(:ACTOR_STATE_CRASHED) == :crashed
    assert Actor.state(:ACTOR_STATE_DELETING) == :deleting
    assert Actor.state(:ACTOR_STATE_REVERTING) == :reverting
  end

  test "a state from a newer Substrate is :unknown" do
    assert Actor.state(42) == :unknown

    # Field 1 (state), varint 42.
    assert Actor.state(Api.ActorStatus.decode(<<8, 42>>).state) == :unknown
  end

  test "builds an actor from the proto" do
    proto = %Api.Actor{
      metadata: %Api.ResourceMetadata{atespace: "bree-dev", name: "a1", uid: "u-1", version: 3},
      actor_template: %Api.ObjectRef{atespace: "bree-dev", name: "tmpl"},
      status: %Api.ActorStatus{
        state: :ACTOR_STATE_CRASHED,
        crash: %Api.ActorCrash{message: "oom"}
      }
    }

    assert Actor.from_proto(proto) == %Actor{
             atespace: "bree-dev",
             name: "a1",
             uid: "u-1",
             version: 3,
             template: "bree-dev/tmpl",
             state: :crashed,
             crash_message: "oom"
           }
  end

  test "a template is qualified or in the actor's atespace" do
    assert Actor.template_ref("bree-dev", "shared/tmpl") ==
             %Api.ObjectRef{atespace: "shared", name: "tmpl"}

    assert Actor.template_ref("bree-dev", "tmpl") ==
             %Api.ObjectRef{atespace: "bree-dev", name: "tmpl"}
  end

  test "errors carry the gRPC status and its name" do
    assert %Error{status: 5, code: :not_found, message: "gone"} = Error.new(5, "gone")
    assert %Error{status: 14, code: :unavailable, message: ""} = Error.new(:unavailable, nil)
    assert %Error{status: 99, code: :unknown} = Error.new(99, "?")
  end
end
