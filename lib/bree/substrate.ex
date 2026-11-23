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

  @callback create_actor(atespace, name, template) :: result(Actor.t())
  @callback get_actor(atespace, name) :: result(Actor.t())
  @callback suspend_actor(atespace, name, suspend_mode) :: result(Actor.t())
  @callback delete_actor(atespace, name) :: result(Actor.t())
  @callback put_egress_policy(atespace, name, [EgressPolicy.rule()]) ::
              result(EgressPolicy.t())

  @doc "Creates an actor from an actor template."
  @spec create_actor(atespace, name, template) :: result(Actor.t())
  def create_actor(atespace, name, template), do: impl().create_actor(atespace, name, template)

  @doc "Fetches an actor."
  @spec get_actor(atespace, name) :: result(Actor.t())
  def get_actor(atespace, name), do: impl().get_actor(atespace, name)

  @doc """
  Suspends an actor to a snapshot. `:sync` returns once the snapshot is in
  durable storage; `:async` once it is captured on the node.
  """
  @spec suspend_actor(atespace, name, suspend_mode) :: result(Actor.t())
  def suspend_actor(atespace, name, mode) when mode in [:async, :sync],
    do: impl().suspend_actor(atespace, name, mode)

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
