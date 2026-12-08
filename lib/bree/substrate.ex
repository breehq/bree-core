defmodule Bree.Substrate do
  @moduledoc """
  The core's client for Agent Substrate's control API (`substrate.ateapi.v1.Control`).

  This facade dispatches to the implementation configured under
  `config :bree, Bree.Substrate, impl: ...`: `Bree.Substrate.GRPC` in dev and
  prod, `Bree.SubstrateMock` in tests. Every function returns
  `{:ok, result}` or `{:error, %Bree.Substrate.Error{}}` and never raises on
  an RPC failure.
  """

  alias Bree.Substrate.{Actor, EgressPolicy, Error}

  @type atespace :: String.t()
  @type name :: String.t()
  @typedoc "`\"<atespace>/<name>\"`, or a bare name in the actor's own atespace."
  @type template :: String.t()
  @type suspend_mode :: :async | :sync
  @type result(t) :: {:ok, t} | {:error, Error.t()}

  @typedoc "A template's golden snapshot: its tag once built, or the error that stopped it."
  @type template_status :: %{golden_tag: String.t() | nil, error: String.t() | nil}

  @callback create_atespace(atespace) :: result(:ok)
  @callback create_actor_template(atespace, name, Substrate.Ateapi.V1.ActorTemplate.t()) ::
              result(:ok)
  @callback get_actor_template(atespace, name) :: result(template_status)
  @callback create_actor(atespace, name, template) :: result(Actor.t())
  @callback fork_actor(atespace, name, template, tag :: name) :: result(Actor.t())
  @callback create_tag(atespace, name, actor :: name) :: result(:ok)
  @callback get_tag(atespace, name) :: result(%{ready: boolean})
  @callback get_actor(atespace, name) :: result(Actor.t())
  @callback suspend_actor(atespace, name, suspend_mode) :: result(Actor.t())
  @callback revert_actor(atespace, name) :: result(Actor.t())
  @callback delete_actor(atespace, name) :: result(Actor.t())
  @callback put_egress_policy(atespace, name, [EgressPolicy.rule()]) ::
              result(EgressPolicy.t())
  @callback list_actors(atespace) :: result([Actor.t()])
  @callback list_workers() :: result([%{name: String.t(), pool: String.t()}])

  @doc "Creates an atespace. One that exists already is `{:ok, :ok}`."
  def create_atespace(atespace), do: impl().create_atespace(atespace)

  @doc "Creates an actor template from a spec (metadata is set here). One that exists already is `{:ok, :ok}`."
  def create_actor_template(atespace, name, spec),
    do: impl().create_actor_template(atespace, name, spec)

  @doc "A template's golden snapshot status."
  def get_actor_template(atespace, name), do: impl().get_actor_template(atespace, name)

  @doc "Creates an actor from an actor template."
  @spec create_actor(atespace, name, template) :: result(Actor.t())
  def create_actor(atespace, name, template), do: impl().create_actor(atespace, name, template)

  @doc "Creates an actor from a tag's snapshot. The tag must come from an actor of the same template."
  def fork_actor(atespace, name, template, tag),
    do: impl().fork_actor(atespace, name, template, tag)

  @doc "Tags a suspended actor's snapshot. The tag outlives the actor."
  def create_tag(atespace, name, actor), do: impl().create_tag(atespace, name, actor)

  @doc "Whether a tag's snapshot is in durable storage, so actors can fork from it."
  def get_tag(atespace, name), do: impl().get_tag(atespace, name)

  @doc "Fetches an actor."
  @spec get_actor(atespace, name) :: result(Actor.t())
  def get_actor(atespace, name), do: impl().get_actor(atespace, name)

  @doc "Every actor in an atespace, with its state and the worker it's on."
  def list_actors(atespace), do: impl().list_actors(atespace)

  @doc "The workers sandboxes can run on."
  def list_workers, do: impl().list_workers()

  @doc """
  Suspends an actor to a snapshot. `:sync` returns once the snapshot is in
  durable storage; `:async` once it is captured on the node.
  """
  @spec suspend_actor(atespace, name, suspend_mode) :: result(Actor.t())
  def suspend_actor(atespace, name, mode) when mode in [:async, :sync],
    do: impl().suspend_actor(atespace, name, mode)

  @doc "Returns a crashed or running actor to its last stored snapshot, suspended."
  @spec revert_actor(atespace, name) :: result(Actor.t())
  def revert_actor(atespace, name), do: impl().revert_actor(atespace, name)

  @doc "Deletes an actor. Returns the actor as it stood when deletion began."
  @spec delete_actor(atespace, name) :: result(Actor.t())
  def delete_actor(atespace, name), do: impl().delete_actor(atespace, name)

  @doc """
  Creates the actor's egress policy, or replaces its rules if it exists.
  See `Bree.Substrate.EgressPolicy` for the shape of `rules`.
  """
  @spec put_egress_policy(atespace, name, [EgressPolicy.rule()]) :: result(EgressPolicy.t())
  def put_egress_policy(atespace, actor_name, rules),
    do: impl().put_egress_policy(atespace, actor_name, rules)

  @doc false
  def child_spec(_opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, []}}
  end

  @doc false
  def start_link do
    impl = impl()

    if Code.ensure_loaded?(impl) and function_exported?(impl, :start_link, 1) do
      impl.start_link([])
    else
      :ignore
    end
  end

  defp impl, do: Application.fetch_env!(:bree, __MODULE__) |> Keyword.fetch!(:impl)
end
