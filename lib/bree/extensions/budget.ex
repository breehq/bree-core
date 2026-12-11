defmodule Bree.Extensions.Budget do
  @moduledoc """
  An extension's concurrency limits, held across nodes (ADR 0030). Starting a
  task or an agent takes a slot first: under a lock per extension and kind,
  what's running plus slots taken and not yet filled is counted, and a slot
  is recorded only below the limit. The caller frees it once what it started
  counts as running, or failed to start. A slot from a node that died frees
  itself after five minutes.
  """

  import Ecto.Query
  alias Bree.Repo
  alias Bree.Extensions.Actions.Origins

  @lock_namespace 30_031
  @ttl_s 300

  @doc "Takes a slot of `kind` below `limit`, counting `running.()` too. `{:ok, ref}` or `:limited`."
  def take(ctx, kind, limit, running) do
    {:ok, result} =
      Repo.transact(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock($1, hashtext($2))", [
          @lock_namespace,
          ctx.extension.id <> ":" <> kind
        ])

        since = DateTime.add(DateTime.utc_now(), -@ttl_s, :second)

        taken =
          Repo.aggregate(
            from(o in "extension_origins",
              where:
                o.extension_id == type(^ctx.extension.id, :binary_id) and
                  o.kind == ^("slot:" <> kind) and o.inserted_at > ^since
            ),
            :count
          )

        if running.() + taken >= limit do
          {:ok, :limited}
        else
          ref = UUIDv7.generate()
          Origins.record(ctx, "slot:" <> kind, ref)
          {:ok, {:ok, ref}}
        end
      end)

    result
  end

  @doc "Frees a slot."
  def free(ctx, kind, ref) do
    Repo.delete_all(
      from o in "extension_origins",
        where:
          o.extension_id == type(^ctx.extension.id, :binary_id) and o.kind == ^("slot:" <> kind) and
            o.ref == ^ref
    )

    :ok
  end
end
