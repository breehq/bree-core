defmodule Bree.Substrate.GRPC do
  @moduledoc """
  `Bree.Substrate` over gRPC with TLS 1.3.

  Configured under `config :bree, Bree.Substrate.GRPC`:

    * `:endpoint` - `host:port` to dial
    * `:server_name` - the name verified on the server certificate and sent
      as SNI, independent of the host dialed (`api.ate-system.svc`)
    * `:ca_file` - PEM bundle of the CA that signs ateapi's serving certificate
    * `:token_file` - service-account token sent as `authorization: Bearer`.
      Read on every call, since it is rotated.
    * `:timeout` - per-RPC timeout in ms (default 30s; sync suspend gets 5 min)

  `start_link/1` runs one supervised `GRPC.Client.Connection` that redials
  with backoff. RPCs made while it is down fail with `:unavailable`.
  """

  @behaviour Bree.Substrate

  alias Bree.Substrate.{Actor, EgressPolicy, Error}
  alias Substrate.Ateapi.V1, as: Api
  alias Substrate.Ateapi.V1.Control.Stub

  @connection __MODULE__
  @default_timeout 30_000
  @sync_suspend_timeout 300_000
  @policy_name "default"

  @doc false
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  end

  @doc "Starts the connection to ateapi, linked to the caller."
  def start_link(opts) do
    config = Keyword.merge(config(), opts)

    cred =
      GRPC.Credential.new(
        ssl: [
          verify: :verify_peer,
          versions: [:"tlsv1.3"],
          cacertfile: Keyword.fetch!(config, :ca_file),
          server_name_indication: config |> Keyword.fetch!(:server_name) |> String.to_charlist()
        ]
      )

    GRPC.Client.Connection.start_link(Keyword.fetch!(config, :endpoint),
      name: @connection,
      cred: cred,
      adapter: GRPC.Client.Adapters.Mint,
      adapter_opts: [retry: :infinity, keepalive: 30_000, keepalive_tolerance: 2]
    )
  end

  @doc "Waits until the connection is established."
  @spec await_ready(timeout()) :: :ok | {:error, term()}
  def await_ready(timeout \\ 5_000), do: GRPC.Client.Connection.await_ready(@connection, timeout)

  @impl Bree.Substrate
  def create_actor(atespace, name, template) do
    request = %Api.CreateActorRequest{
      actor: %Api.Actor{
        metadata: %Api.ResourceMetadata{atespace: atespace, name: name},
        actor_template: Actor.template_ref(atespace, template)
      }
    }

    with {:ok, actor} <- call(:create_actor, request), do: {:ok, Actor.from_proto(actor)}
  end

  @impl Bree.Substrate
  def fork_actor(atespace, name, template, tag) do
    request = %Api.CreateActorRequest{
      actor: %Api.Actor{
        metadata: %Api.ResourceMetadata{atespace: atespace, name: name},
        actor_template: Actor.template_ref(atespace, template),
        source_tag: ref(atespace, tag)
      }
    }

    with {:ok, actor} <- call(:create_actor, request), do: {:ok, Actor.from_proto(actor)}
  end

  @impl Bree.Substrate
  def create_tag(atespace, name, actor) do
    request = %Api.CreateTagRequest{
      tag: %Api.Tag{
        metadata: %Api.ResourceMetadata{atespace: atespace, name: name},
        scope: :TAG_SCOPE_ATESPACE,
        source_actor: ref(atespace, actor)
      }
    }

    case call(:create_tag, request, timeout: @sync_suspend_timeout) do
      {:ok, _} -> {:ok, :ok}
      {:error, %Error{code: :already_exists}} -> {:ok, :ok}
      {:error, e} -> {:error, e}
    end
  end

  @impl Bree.Substrate
  def get_tag(atespace, name) do
    with {:ok, tag} <- call(:get_tag, %Api.GetTagRequest{tag: ref(atespace, name)}) do
      durable = tag.status && tag.status.snapshot && tag.status.snapshot.durable_snapshot
      {:ok, %{ready: durable != nil and durable.state == :SNAPSHOT_STORAGE_STATE_COMPLETED}}
    end
  end

  @impl Bree.Substrate
  def create_atespace(atespace) do
    request = %Api.CreateAtespaceRequest{
      atespace: %Api.Atespace{metadata: %Api.ResourceMetadata{name: atespace}}
    }

    case call(:create_atespace, request) do
      {:ok, _} -> {:ok, :ok}
      {:error, %Error{code: :already_exists}} -> {:ok, :ok}
      {:error, e} -> {:error, e}
    end
  end

  @impl Bree.Substrate
  def create_actor_template(atespace, name, %Api.ActorTemplate{} = spec) do
    template = %{
      spec
      | metadata: %Api.ResourceMetadata{atespace: atespace, name: name},
        status: nil
    }

    case call(:create_actor_template, %Api.CreateActorTemplateRequest{actor_template: template}) do
      {:ok, _} -> {:ok, :ok}
      {:error, %Error{code: :already_exists}} -> {:ok, :ok}
      {:error, e} -> {:error, e}
    end
  end

  @impl Bree.Substrate
  def get_actor_template(atespace, name) do
    with {:ok, template} <-
           call(:get_actor_template, %Api.GetActorTemplateRequest{
             actor_template: ref(atespace, name)
           }) do
      golden = template.status && template.status.golden_snapshot_status
      tag = golden && golden.golden_tag && golden.golden_tag.name
      error = golden && golden.error_message

      {:ok, %{golden_tag: blank(tag), error: blank(error)}}
    end
  end

  defp blank(""), do: nil
  defp blank(s), do: s

  @impl Bree.Substrate
  def get_actor(atespace, name) do
    request = %Api.GetActorRequest{actor: ref(atespace, name)}
    with {:ok, actor} <- call(:get_actor, request), do: {:ok, Actor.from_proto(actor)}
  end

  @impl Bree.Substrate
  def list_actors(atespace), do: list_actors(atespace, "", [])

  defp list_actors(atespace, token, acc) do
    request = %Api.ListActorsRequest{
      atespace: atespace,
      options: %Api.ListOptions{page_size: 500, page_token: token}
    }

    with {:ok, reply} <- call(:list_actors, request) do
      acc = acc ++ Enum.map(reply.actors, &Actor.from_proto/1)

      case reply.next_page_token do
        "" -> {:ok, acc}
        next -> list_actors(atespace, next, acc)
      end
    end
  end

  @impl Bree.Substrate
  def list_workers do
    request = %Api.ListWorkersRequest{options: %Api.ListOptions{page_size: 500}}

    with {:ok, reply} <- call(:list_workers, request) do
      workers =
        for w <- reply.workers,
            do: %{name: (w.metadata && w.metadata.name) || w.worker_pod, pool: w.worker_pool}

      {:ok, workers}
    end
  end

  @impl Bree.Substrate
  def suspend_actor(atespace, name, mode) when mode in [:async, :sync] do
    {durability, timeout} =
      case mode do
        :sync -> {:DURABILITY_MODE_SYNCHRONOUS, @sync_suspend_timeout}
        :async -> {:DURABILITY_MODE_ASYNCHRONOUS, timeout()}
      end

    request = %Api.SuspendActorRequest{
      actor: ref(atespace, name),
      options: %Api.SuspendOptions{mode: durability}
    }

    with {:ok, %Api.SuspendActorResponse{actor: actor}} <-
           call(:suspend_actor, request, timeout: timeout),
         do: {:ok, Actor.from_proto(actor)}
  end

  @impl Bree.Substrate
  def revert_actor(atespace, name) do
    request = %Api.RevertActorRequest{actor: ref(atespace, name)}

    with {:ok, %Api.RevertActorResponse{actor: actor}} <-
           call(:revert_actor, request, timeout: @sync_suspend_timeout),
         do: {:ok, Actor.from_proto(actor)}
  end

  @impl Bree.Substrate
  def delete_actor(atespace, name) do
    request = %Api.DeleteActorRequest{actor: ref(atespace, name)}
    with {:ok, actor} <- call(:delete_actor, request), do: {:ok, Actor.from_proto(actor)}
  end

  @impl Bree.Substrate
  def put_egress_policy(atespace, actor_name, rules) do
    with {:ok, proto_rules} <- EgressPolicy.rules_to_proto(rules),
         {:ok, policy} <- upsert_policy(atespace, actor_name, proto_rules) do
      {:ok, EgressPolicy.from_proto(policy, actor_name)}
    end
  end

  defp upsert_policy(atespace, actor_name, rules, attempts \\ 2) do
    actor = ref(atespace, actor_name)

    case call(:get_actor_egress_policy, %Api.GetActorEgressPolicyRequest{
           actor: actor,
           name: @policy_name
         }) do
      {:ok, %Api.EgressPolicy{metadata: meta}} ->
        call(:update_actor_egress_policy, %Api.UpdateActorEgressPolicyRequest{
          actor: actor,
          egress_policy: %Api.EgressPolicy{metadata: meta, rules: rules}
        })

      {:error, %Error{code: :not_found}} ->
        create = %Api.CreateActorEgressPolicyRequest{
          actor: actor,
          egress_policy: %Api.EgressPolicy{
            metadata: %Api.ResourceMetadata{atespace: atespace, name: @policy_name},
            rules: rules
          }
        }

        case call(:create_actor_egress_policy, create) do
          {:error, %Error{code: :already_exists}} when attempts > 1 ->
            upsert_policy(atespace, actor_name, rules, attempts - 1)

          result ->
            result
        end

      error ->
        error
    end
  end

  defp call(rpc, request, opts \\ []) do
    with {:ok, channel} <- channel(),
         {:ok, token} <- token() do
      opts =
        Keyword.merge(
          [timeout: timeout(), metadata: %{"authorization" => "Bearer " <> token}],
          opts
        )

      rpc |> invoke(channel, request, opts) |> normalize()
    end
  end

  defp invoke(rpc, channel, request, opts) do
    apply(Stub, rpc, [channel, request, opts])
  rescue
    e -> {:error, Error.new(:unavailable, Exception.message(e))}
  catch
    :exit, reason -> {:error, Error.new(:unavailable, "exit: #{inspect(reason)}")}
  end

  defp normalize({:ok, reply}), do: {:ok, reply}
  defp normalize({:ok, reply, _headers}), do: {:ok, reply}
  defp normalize({:error, %Error{}} = error), do: error

  defp normalize({:error, %GRPC.RPCError{status: status, message: message}}),
    do: {:error, Error.new(status, message)}

  defp normalize({:error, reason}), do: {:error, Error.new(:unknown, inspect(reason))}

  defp channel do
    case GRPC.Client.Connection.get_channel(@connection) do
      {:ok, channel} -> {:ok, channel}
      {:error, _} -> {:error, Error.new(:unavailable, "Substrate connection is not running")}
    end
  end

  defp token do
    path = Keyword.fetch!(config(), :token_file)

    case File.read(path) do
      {:ok, contents} ->
        case String.trim(contents) do
          "" -> {:error, Error.new(:unauthenticated, "token file #{path} is empty")}
          token -> {:ok, token}
        end

      {:error, reason} ->
        {:error,
         Error.new(
           :unauthenticated,
           "cannot read token file #{path}: #{:file.format_error(reason)}"
         )}
    end
  end

  defp ref(atespace, name), do: %Api.ObjectRef{atespace: atespace, name: name}

  defp timeout, do: Keyword.get(config(), :timeout, @default_timeout)

  defp config, do: Application.get_env(:bree, __MODULE__, [])
end
