defmodule Bree.Extensions.Actions do
  @moduledoc """
  What a worker may do while it handles a delivery (protocol, *Actions*).
  Each call is authenticated by the delivery's lease token, checked against
  what the extension declared and an owner approved, and, when it changes
  something, journaled by the delivery and its position (`Journal`), so a
  retried handler doesn't act twice.
  """

  require Logger
  import Ecto.Query
  alias Bree.{Audit, Repo}
  alias Bree.Accounts.Principal

  alias Bree.Extensions.{
    WorkflowInstance,
    Deliveries,
    Extension,
    Journal,
    Limits,
    Router,
    Version
  }

  @effects ~w(tasks.start tasks.message tasks.stop tasks.cancel agents.run slack.post slack.update slack.dm slack.handoff
    workflow_instances.emit keys.claim keys.release activity.publish)
  @reads ~w(tasks.get people.lookup log)
  @http ~w(github.request http.request)
  # Performed in the journal's own transaction: exactly once.
  @internal ~w(workflow_instances.emit keys.claim keys.release activity.publish tasks.message tasks.stop tasks.cancel)

  defmodule Context do
    @moduledoc false
    defstruct [
      :org_id,
      :instance,
      :extension,
      :version,
      :principal,
      :delivery_id,
      :attempt,
      :basis_seq,
      :hops,
      :event_id,
      :delivery,
      :on_behalf_of
    ]
  end

  @doc "The context of the lease `token` belongs to, while it's current."
  @spec authenticate(String.t()) :: {:ok, %Context{}} | {:error, :stale}
  def authenticate(token) when is_binary(token) do
    with {:ok, raw} <- Base.url_decode64(token, padding: false),
         hash = Deliveries.hash(raw),
         now = Bree.Clock.now(),
         %WorkflowInstance{} = instance <-
           Repo.system(fn ->
             Repo.one(
               from a in WorkflowInstance,
                 where:
                   a.lease_token_hash == ^hash and a.lease_expires_at > ^now and
                     not is_nil(a.lease_delivery_id)
             )
           end) do
      Repo.put_org(instance.org_id)
      extension = Repo.get!(Extension, instance.extension_id)
      principal = Repo.get!(Principal, extension.principal_id)
      delivery = Repo.get(Bree.Extensions.Delivery, instance.lease_delivery_id)
      version = leased_version(delivery, extension)

      {:ok,
       %Context{
         org_id: instance.org_id,
         instance: instance,
         extension: extension,
         version: version,
         principal: principal,
         delivery_id: instance.lease_delivery_id,
         attempt: instance.lease_attempt,
         basis_seq: (delivery && delivery.event_seq) || Bree.Events.last_seq(instance.org_id),
         event_id: delivery && delivery.event_id,
         hops: if(delivery, do: hops(delivery), else: instance.lease_hops),
         delivery: delivery
       }}
    else
      _ -> {:error, :stale}
    end
  end

  def authenticate(_), do: {:error, :stale}

  # A delivery is checked against the version it was sent to, even after an upgrade; a tool call against the live one.
  defp leased_version(%{version_id: id}, _extension) when is_binary(id),
    do: Repo.get!(Version, id)

  defp leased_version(_delivery, extension), do: Repo.get!(Version, extension.active_version_id)

  defp hops(%{event_id: id}) when is_binary(id) do
    case Repo.get(Bree.Events.Event, id) do
      %{causation: %{"hops" => h}} when is_integer(h) -> h
      _ -> 0
    end
  end

  defp hops(%{payload: %{"event" => %{"causation" => %{"hops" => h}}}}) when is_integer(h), do: h
  defp hops(_), do: 0

  @doc """
  Performs `action` with `args`. `seq` is the call's position among the
  handler's effects, required for effects. Returns `{:ok, result}` or
  `{:error, code, message}` (or `{:error, code, message, extra}`).
  """
  def call(%Context{} = ctx, action, args, seq) when is_map(args) do
    meta = [
      org_id: ctx.org_id,
      extension: ctx.extension.name,
      workflow_instance: ctx.instance.id,
      delivery: ctx.delivery_id,
      call: action,
      seq: seq
    ]

    result =
      cond do
        action in @reads ->
          perform(ctx, action, args)

        action in @http and String.upcase(args["method"] || "GET") == "GET" ->
          perform(ctx, action, args)

        action in @effects or action in @http ->
          journaled(ctx, action, args, seq)

        true ->
          {:error, "invalid", "#{action} isn't an action"}
      end

    case result do
      {:ok, _} ->
        Logger.info("extension called #{action}", meta)

      {:error, code, message} ->
        Logger.warning("extension's #{action} refused (#{code}): #{message}", meta)

      {:error, code, message, _} ->
        Logger.warning("extension's #{action} refused (#{code}): #{message}", meta)
    end

    Bree.Extensions.Feed.call(ctx, action, args, result)
    result
  end

  defp journaled(_ctx, action, _args, seq) when not is_integer(seq) or seq < 1,
    do: {:error, "invalid", "#{action} changes something, so it needs bree-call-seq"}

  defp journaled(ctx, action, args, seq) do
    case Journal.lookup(ctx.delivery_id, seq, action, args) do
      {:done, response} ->
        replay(response)

      :pending when action == "tasks.start" ->
        case Bree.Extensions.Actions.Tasks.recover(ctx, seq) do
          {:ok, result} = ok ->
            Journal.complete(ctx, seq, %{"ok" => true, "result" => result})
            ok

          nil ->
            {:error, "unknown_outcome",
             "an earlier attempt started a task and never recorded the answer; read the current state instead of starting it again"}
        end

      :pending ->
        {:error, "unknown_outcome",
         "an earlier attempt sent #{action} and never recorded the answer; read the current state instead of sending it again"}

      :nondeterministic ->
        {:error, "nondeterministic",
         "call #{seq} of this delivery was a different #{action} call in an earlier attempt; handlers must make the same calls in the same order"}

      :none ->
        fresh(ctx, action, args, seq)
    end
  end

  # A call not journaled yet. The journal row is claimed before anything is
  # done, so two requests at one position can't both act; it's keyed by the
  # arguments as sent, `as` and `intent` included.
  defp fresh(ctx, action, args, seq) do
    with :ok <- loop_guard(ctx, action, args),
         {:ok, ctx, perform_args, intent} <- as_person(ctx, action, args) do
      if action in @internal,
        do: internal(ctx, action, args, perform_args, intent, seq),
        else: external(ctx, action, args, perform_args, intent, seq)
    end
  end

  defp as_person(ctx, action, %{"as" => _} = args) do
    case Bree.Extensions.Actions.AsPerson.authorize(ctx, action, args) do
      {:ok, person, intent} ->
        {:ok, %{ctx | on_behalf_of: person}, Map.drop(args, ["as", "intent"]), intent}

      error ->
        error
    end
  end

  defp as_person(ctx, _action, args), do: {:ok, ctx, args, nil}

  # Effects that reach people or other systems stop where a chain of
  # extension-caused events has grown too long.
  @guarded ~w(tasks.start tasks.message agents.run slack.post slack.dm slack.update workflow_instances.emit github.request http.request)

  defp loop_guard(ctx, action, _args) do
    if action in @guarded and ctx.hops >= max_hops(),
      do:
        {:error, "limited",
         "this is #{ctx.hops} steps of extensions acting on each other's effects from anything a person did; it stops here"},
      else: :ok
  end

  @doc "Who an effect is attributed to: the person a click authorized it for, else the extension."
  def attributed(%Context{on_behalf_of: %{id: id}}), do: id
  def attributed(%Context{principal: p}), do: p.id

  defp internal(ctx, action, args, perform_args, intent, seq) do
    Repo.transact(fn ->
      fenced!(ctx)
      claim!(ctx, seq, action, args)
      use_intent!(ctx, intent)
      result = perform(ctx, action, perform_args, seq)
      Journal.complete(ctx, seq, response(result))
      {:ok, result}
    end)
    |> case do
      {:ok, result} -> result
      {:error, :stale} -> {:error, "stale", "the delivery's lease moved on"}
      {:error, :claimed} -> journaled(ctx, action, args, seq)
      {:error, {:intent, _, _} = e} -> intent_error(e)
    end
  end

  defp external(ctx, action, args, perform_args, intent, seq) do
    Repo.transact(fn ->
      fenced!(ctx)
      claim!(ctx, seq, action, args)
      use_intent!(ctx, intent)
      {:ok, :claimed}
    end)
    |> case do
      {:ok, :claimed} ->
        result =
          try do
            perform(ctx, action, perform_args, seq)
          rescue
            e ->
              Logger.error(
                "extension action #{action} crashed: " <>
                  Exception.format(:error, e, __STACKTRACE__)
              )

              {:error, "invalid", "the core couldn't perform #{action} with these arguments"}
          end

        if nothing_happened?(result),
          do: Journal.forget(ctx, seq),
          else: Journal.complete(ctx, seq, response(result))

        result

      {:error, :stale} ->
        {:error, "stale", "the delivery's lease moved on"}

      {:error, :claimed} ->
        journaled(ctx, action, args, seq)

      {:error, {:intent, _, _} = e} ->
        intent_error(e)
    end
  end

  # Failures where the request didn't take effect: a retry may send it again.
  defp nothing_happened?({:error, "invalid", _}), do: true
  defp nothing_happened?({:error, "limited", _}), do: true
  defp nothing_happened?({:error, "limited", _, _}), do: true
  defp nothing_happened?({:error, "failed", _}), do: true

  defp nothing_happened?({:error, "failed", _, %{"status" => s}}) when s in [429, 502, 503, 504],
    do: true

  defp nothing_happened?(_), do: false

  defp claim!(ctx, seq, action, args) do
    if Journal.claim(ctx, seq, action, args), do: :ok, else: Repo.rollback(:claimed)
  end

  defp use_intent!(_ctx, nil), do: :ok

  defp use_intent!(ctx, intent) do
    case Bree.Extensions.Actions.AsPerson.use_once(intent, ctx.on_behalf_of, ctx) do
      :ok -> :ok
      {:error, code, message} -> Repo.rollback({:intent, code, message})
    end
  end

  defp intent_error({:intent, code, message}), do: {:error, code, message}

  defp response({:ok, r}), do: %{"ok" => true, "result" => r}
  defp response({:error, c, m}), do: %{"ok" => false, "code" => c, "message" => m}

  defp response({:error, c, m, e}),
    do: %{"ok" => false, "code" => c, "message" => m, "extra" => e}

  defp replay(%{"ok" => true, "result" => r}), do: {:ok, r}
  defp replay(%{"ok" => false, "code" => c, "message" => m, "extra" => e}), do: {:error, c, m, e}
  defp replay(%{"ok" => false, "code" => c, "message" => m}), do: {:error, c, m}

  # The lease is still this attempt's, for this delivery; locks the workflow instance row for the transaction.
  defp fenced!(ctx) do
    case Repo.one(
           from a in WorkflowInstance,
             where:
               a.id == ^ctx.instance.id and a.lease_attempt == ^ctx.attempt and
                 a.lease_delivery_id == ^ctx.delivery_id,
             lock: "FOR SHARE",
             select: a.id
         ) do
      nil -> Repo.rollback(:stale)
      _ -> :ok
    end
  end

  defp perform(ctx, action, args, seq \\ nil)

  defp perform(ctx, "github.request", args, seq),
    do: Bree.Extensions.Actions.GitHub.request(ctx, args, seq)

  defp perform(ctx, "http.request", args, _seq),
    do: Bree.Extensions.Actions.HTTP.request(ctx, args)

  defp perform(ctx, "tasks." <> _ = action, args, seq),
    do: Bree.Extensions.Actions.Tasks.call(ctx, action, args, seq)

  defp perform(ctx, "slack." <> _ = action, args, seq),
    do: Bree.Extensions.Actions.Slack.call(ctx, action, args, seq)

  defp perform(ctx, "agents.run", args, seq), do: Bree.Extensions.AgentRuns.start(ctx, args, seq)

  defp perform(ctx, "people.lookup", args, _seq),
    do: Bree.Extensions.Actions.People.lookup(ctx, args)

  defp perform(ctx, "workflow_instances.emit", args, seq), do: emit(ctx, args, seq)
  defp perform(ctx, "keys.claim", args, _seq), do: claim(ctx, args)
  defp perform(ctx, "keys.release", args, _seq), do: release(ctx, args)
  defp perform(ctx, "activity.publish", args, _seq), do: publish(ctx, args)
  defp perform(ctx, "log", args, _seq), do: log(ctx, args)

  ## workflow_instances.emit

  defp emit(ctx, %{"type" => type, "key" => key} = args, seq)
       when is_binary(type) and is_binary(key) do
    types = Enum.map(ctx.version.manifest["workflow_instances"], & &1["type"])

    cond do
      type not in types ->
        {:error, "invalid", "no workflow instance type #{type}"}

      byte_size(key) > 1000 or key == "" ->
        {:error, "invalid", "key must be 1 to 1000 bytes"}

      ctx.hops >= max_hops() ->
        {:error, "limited",
         "this event is #{ctx.hops} steps from anything a person did; emits stop here"}

      true ->
        existing = Router.instance_for(ctx.extension.id, type, key)
        refusal = (existing == nil and args["create"] == true) && Limits.refusal(ctx.extension)

        instance =
          existing ||
            (args["create"] == true && !refusal &&
               Router.create_instance(ctx.extension, type, key)) || nil

        case instance do
          nil when is_binary(refusal) ->
            Limits.refused(ctx.extension, type, key, refusal)
            {:error, "limited", refusal}

          nil ->
            {:error, "not_found",
             "no #{type} workflow instance holds #{key}; pass create: true to start one"}

          %WorkflowInstance{} = target ->
            event =
              Bree.Events.synthetic(
                "bree",
                "workflow_instance.emitted",
                %{
                  "from" => %{"type" => ctx.instance.type, "key" => ctx.instance.key},
                  "payload" => args["payload"]
                },
                causation: %{
                  "extension" => ctx.extension.name,
                  "workflow_instance_id" => ctx.instance.id,
                  "hops" => ctx.hops + 1
                }
              )

            Router.insert_delivery(target, %{
              kind: "emitted",
              dedupe: "emit:#{ctx.delivery_id}:#{seq}",
              payload: %{"event" => event}
            })

            Deliveries.wake(target)
            {:ok, %{"workflow_instance_id" => target.id}}
        end
    end
  end

  defp emit(_ctx, _args, _seq), do: {:error, "invalid", "emit needs type and key"}

  ## keys

  defp claim(ctx, %{"key" => key}) when is_binary(key) and byte_size(key) in 1..1000 do
    Router.lock!(ctx.org_id)

    {n, _} =
      Repo.insert_all(
        "extension_workflow_instance_keys",
        [
          %{
            org_id: Ecto.UUID.dump!(ctx.org_id),
            extension_id: Ecto.UUID.dump!(ctx.extension.id),
            workflow_instance_type: ctx.instance.type,
            key: key,
            workflow_instance_id: Ecto.UUID.dump!(ctx.instance.id),
            claimed_seq: ctx.basis_seq
          }
        ],
        on_conflict: :nothing
      )

    holder = Router.instance_for(ctx.extension.id, ctx.instance.type, key)

    cond do
      n == 1 ->
        Router.catch_up_key(
          ctx.instance,
          ctx.extension,
          ctx.version.permissions,
          key,
          ctx.basis_seq
        )

        Deliveries.wake(ctx.instance)
        {:ok, %{"claimed" => key}}

      holder && holder.id == ctx.instance.id ->
        {:ok, %{"claimed" => key}}

      true ->
        {:error, "conflict", "another #{ctx.instance.type} workflow instance holds #{key}"}
    end
  end

  defp claim(_ctx, _), do: {:error, "invalid", "claim needs a key of 1 to 1000 bytes"}

  defp release(ctx, %{"key" => key}) when is_binary(key) do
    if key == ctx.instance.key do
      {:error, "invalid", "a workflow instance can't release the key it was created with"}
    else
      Repo.delete_all(
        from k in "extension_workflow_instance_keys",
          where:
            k.workflow_instance_id == type(^ctx.instance.id, :binary_id) and k.key == ^key and
              k.workflow_instance_type == ^ctx.instance.type
      )

      {:ok, %{"released" => key}}
    end
  end

  defp release(_ctx, _), do: {:error, "invalid", "release needs a key"}

  ## activity and logs

  defp publish(ctx, %{"text" => text} = args) when is_binary(text) do
    Bree.Activity.publish(ctx.org_id, "extension.activity", %{
      extension: ctx.extension.name,
      workflow_instance_key: ctx.instance.key,
      workflow_instance_type: ctx.instance.type,
      text: String.slice(text, 0, 2000),
      data: args["data"]
    })

    Audit.record!(ctx.org_id, "extension.published",
      principal_id: ctx.principal.id,
      subject: ctx.instance,
      data: %{text: String.slice(text, 0, 2000)}
    )

    {:ok, %{}}
  end

  defp publish(_ctx, _), do: {:error, "invalid", "publish needs text"}

  defp log(ctx, %{"message" => message} = args) when is_binary(message) do
    meta = [
      org_id: ctx.org_id,
      extension: ctx.extension.name,
      version: ctx.version.digest,
      workflow_instance: ctx.instance.id,
      key: ctx.instance.key,
      delivery: ctx.delivery_id,
      source: "extension",
      data: args["data"]
    ]

    message = "extension: " <> String.slice(message, 0, 4000)

    case args["level"] do
      "error" -> Logger.error(message, meta)
      "warn" -> Logger.warning(message, meta)
      "debug" -> Logger.debug(message, meta)
      _ -> Logger.info(message, meta)
    end

    {:ok, %{}}
  end

  defp log(_ctx, _), do: {:error, "invalid", "log needs a message"}

  @doc "How many extension-caused steps an event may be from a person's act."
  def max_hops, do: Application.get_env(:bree, Bree.Extensions, [])[:max_hops] || 8
end
