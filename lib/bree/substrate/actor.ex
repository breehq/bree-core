defmodule Bree.Substrate.Actor do
  @moduledoc "An actor as the core sees it."

  alias Substrate.Ateapi.V1, as: Api

  defstruct [
    :atespace,
    :name,
    :uid,
    :version,
    :template,
    :state,
    :crash_message,
    :worker,
    :updated_ms
  ]

  @type state ::
          :resuming
          | :running
          | :suspending
          | :suspended
          | :crashed
          | :deleting
          | :reverting
          | :unspecified
          | :unknown

  @type t :: %__MODULE__{
          atespace: String.t(),
          name: String.t(),
          uid: String.t(),
          version: integer(),
          template: String.t() | nil,
          state: state(),
          crash_message: String.t() | nil,
          worker: String.t() | nil,
          updated_ms: integer() | nil
        }

  @states %{
    ACTOR_STATE_UNSPECIFIED: :unspecified,
    ACTOR_STATE_RESUMING: :resuming,
    ACTOR_STATE_RUNNING: :running,
    ACTOR_STATE_SUSPENDING: :suspending,
    ACTOR_STATE_SUSPENDED: :suspended,
    ACTOR_STATE_CRASHED: :crashed,
    ACTOR_STATE_DELETING: :deleting,
    ACTOR_STATE_REVERTING: :reverting
  }

  @doc "Maps a proto `ActorState` to an atom. Values this client doesn't know become `:unknown`."
  @spec state(atom() | integer()) :: state()
  def state(proto_state), do: Map.get(@states, proto_state, :unknown)

  @doc false
  @spec from_proto(Api.Actor.t()) :: t()
  def from_proto(%Api.Actor{} = actor) do
    meta = actor.metadata || %Api.ResourceMetadata{}
    status = actor.status || %Api.ActorStatus{}

    %__MODULE__{
      atespace: meta.atespace,
      name: meta.name,
      uid: meta.uid,
      version: meta.version,
      template: ref_string(actor.actor_template),
      state: state(status.state),
      crash_message: status.crash && status.crash.message,
      worker: worker(status.worker_assignment),
      updated_ms: ms(meta.update_time)
    }
  end

  @doc false
  @spec template_ref(String.t(), String.t()) :: Api.ObjectRef.t()
  def template_ref(atespace, template) do
    case String.split(template, "/", parts: 2) do
      [ns, name] -> %Api.ObjectRef{atespace: ns, name: name}
      [name] -> %Api.ObjectRef{atespace: atespace, name: name}
    end
  end

  defp ms(%Google.Protobuf.Timestamp{seconds: s, nanos: n}) when s > 0,
    do: s * 1000 + div(n, 1_000_000)

  defp ms(_), do: nil

  defp worker(%Api.WorkerAssignment{worker: %Api.ObjectRef{name: name}}) when name != "", do: name
  defp worker(%Api.WorkerAssignment{worker_pod: pod}) when pod != "", do: pod
  defp worker(_), do: nil

  defp ref_string(nil), do: nil
  defp ref_string(%Api.ObjectRef{atespace: ns, name: name}), do: "#{ns}/#{name}"
end
