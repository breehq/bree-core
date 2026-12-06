defmodule Bree.Claims do
  @moduledoc """
  Ownership of coordinators (ADR 0028). A coordinator runs on the instance
  that holds its claim, and Postgres says which that is: a claim is acquired,
  or taken over from an instance that's no longer live, in one statement, and
  each time it gets a new epoch from one sequence.

  A process that holds a claim (`hold/1`) is fenced: every transaction in
  which it writes first checks the claim `FOR SHARE`, and that its instance
  is still live (`check!/0`, called by `Bree.Repo`). A takeover waits for
  such a transaction, so what a stale owner writes commits before the
  takeover or not at all.
  """
  import Ecto.Query
  require Logger
  alias Bree.{Instance, Repo}
  alias Bree.Claims.{Claim, Lost}
  alias Bree.Repo.Postgres, as: Pg

  @held :bree_claims

  @doc """
  Claims the coordinator for this instance, if no live instance holds it.
  Returns the claim with its new epoch, or `:taken`. A draining instance
  claims nothing, and neither does one whose own heartbeat has lapsed: a node
  that stalled past its lease must not own anything again until it has
  started over.
  """
  @spec acquire(String.t(), String.t(), Ecto.UUID.t()) :: {:ok, Claim.t()} | :taken
  def acquire(kind, key, org_id) do
    if Instance.draining?(), do: :taken, else: acquire(kind, key, org_id, Instance.id())
  end

  defp acquire(kind, key, org_id, instance) do
    %{rows: rows} =
      Repo.query!(
        """
        INSERT INTO coordinator_claims AS c (kind, key, org_id, instance_id, epoch, inserted_at, updated_at)
        SELECT $1, $2, $3, me.id, nextval('coordinator_epochs'), now(), now()
        FROM core_instances me
        WHERE me.id = $4 AND me.heartbeat_at > now() - make_interval(secs => $5)
        ON CONFLICT (kind, key) DO UPDATE
          SET instance_id = EXCLUDED.instance_id, epoch = EXCLUDED.epoch, updated_at = now()
          WHERE c.instance_id IS NULL OR c.instance_id = EXCLUDED.instance_id OR NOT EXISTS (
            SELECT 1 FROM core_instances i
            WHERE i.id = c.instance_id AND i.heartbeat_at > now() - make_interval(secs => $5)
          )
        RETURNING epoch
        """,
        [kind, key, uuid(org_id), uuid(instance), Instance.lease_s()]
      )

    case rows do
      [[epoch]] ->
        Logger.info("coordinator claimed", claim_meta(kind, key, epoch, org_id))
        {:ok, %Claim{kind: kind, key: key, org_id: org_id, instance_id: instance, epoch: epoch}}

      [] ->
        :taken
    end
  end

  @doc "Makes the calling process the claim's holder: its writes are fenced by it from now on."
  def hold(%Claim{} = claim) do
    Process.put(@held, [claim | held()])
    Bree.Claims.Janitor.watch(self(), claim)
    claim
  end

  @doc """
  Fences the calling process by claims another process holds: it writes only
  while they're held, and they aren't given up when it stops. For work a
  claim's holder does in a process beside its own.
  """
  def fence(claims) when is_list(claims), do: Process.put(@held, claims)

  @doc "The claims the calling process holds."
  def held, do: Process.get(@held, [])

  @doc "Gives the claim up, so any instance can acquire it. Its epoch stays."
  def release(%Claim{kind: kind, key: key, epoch: epoch} = claim) do
    if claim in held() do
      Process.put(@held, List.delete(held(), claim))
      Bree.Claims.Janitor.unwatch(self(), claim)
    end

    {released, _} =
      Repo.with_org(claim.org_id, fn ->
        Repo.update_all(
          from(c in Claim,
            where:
              c.kind == ^kind and c.key == ^key and c.instance_id == ^claim.instance_id and
                c.epoch == ^epoch
          ),
          set: [instance_id: nil, updated_at: DateTime.utc_now()]
        )
      end)

    if released == 1,
      do: Logger.info("coordinator released", claim_meta(kind, key, epoch, claim.org_id))

    :ok
  end

  @doc """
  Makes another instance the claim's owner, at a new epoch: the commit point
  of a handoff. The calling process holds it no more. Returns the new epoch,
  or `:lost` when the claim wasn't the caller's to give.
  """
  def transfer(%Claim{kind: kind, key: key, epoch: epoch} = claim, to_instance) do
    Process.put(@held, List.delete(held(), claim))
    Bree.Claims.Janitor.unwatch(self(), claim)

    %{rows: rows} =
      Repo.with_org(claim.org_id, fn ->
        Repo.query!(
          """
          UPDATE coordinator_claims
          SET instance_id = $1, epoch = nextval('coordinator_epochs'), updated_at = now()
          WHERE kind = $2 AND key = $3 AND instance_id = $4 AND epoch = $5
          RETURNING epoch
          """,
          [uuid(to_instance), kind, key, uuid(claim.instance_id), epoch]
        )
      end)

    case rows do
      [[epoch]] -> {:ok, epoch}
      [] -> :lost
    end
  end

  @doc """
  For a coordinator whose runner has seen an epoch later than its claim's.
  When another instance owns the coordinator now, that's as it should be, and
  this returns `:lost`. When the database still says the claim is the
  caller's, epochs went backwards: a failover lost the commits that gave the
  later ones out. The sequence is moved past `seen`, and the claim gets a new
  epoch, which the calling process holds in place of the old one.
  """
  @spec reacquire(Claim.t(), integer) :: {:ok, Claim.t()} | :lost
  def reacquire(%Claim{kind: kind, key: key, epoch: epoch} = claim, seen) when is_integer(seen) do
    Process.put(@held, List.delete(held(), claim))
    Bree.Claims.Janitor.unwatch(self(), claim)

    {:ok, rows} =
      Repo.with_org(claim.org_id, fn ->
        Repo.transact(fn ->
          Repo.query!(
            "SELECT setval('coordinator_epochs', GREATEST($1::bigint, last_value)) FROM coordinator_epochs",
            [seen]
          )

          %{rows: rows} =
            Repo.query!(
              """
              UPDATE coordinator_claims c
              SET epoch = nextval('coordinator_epochs'), updated_at = now()
              WHERE c.kind = $1 AND c.key = $2 AND c.instance_id = $3 AND c.epoch = $4
                AND EXISTS (
                  SELECT 1 FROM core_instances i
                  WHERE i.id = c.instance_id AND i.heartbeat_at > now() - make_interval(secs => $5)
                )
              RETURNING epoch
              """,
              [kind, key, uuid(claim.instance_id), epoch, Instance.lease_s()]
            )

          {:ok, rows}
        end)
      end)

    case rows do
      [[new]] ->
        Logger.error(
          "coordinator's runner has seen epoch #{seen}, later than its owner's #{epoch}, and the database knows no later owner: epochs went backwards, as after a failover that lost commits. The sequence is past #{seen} now, and the claim is re-acquired",
          claim_meta(kind, key, new, claim.org_id)
        )

        {:ok, hold(%{claim | epoch: new})}

      [] ->
        :lost
    end
  end

  @doc "Gives up this instance's claim on a coordinator whose process is gone."
  def abandon(kind, key) do
    Repo.update_all(
      from(c in Claim,
        where: c.kind == ^kind and c.key == ^key and c.instance_id == ^Instance.id()
      ),
      set: [instance_id: nil, updated_at: DateTime.utc_now()]
    )

    :ok
  end

  @doc "The claim, if this instance owns it: as after it was handed here."
  def mine(kind, key) do
    Repo.one(
      from c in Claim,
        where: c.kind == ^kind and c.key == ^key and c.instance_id == ^Instance.id()
    )
  end

  @doc """
  Checks, inside the caller's transaction, that the calling process still
  holds its claims, and keeps them from being taken until the transaction
  ends. Raises `Bree.Claims.Lost` otherwise.
  """
  def check! do
    for %Claim{kind: kind, key: key, epoch: epoch, instance_id: instance} = claim <- held() do
      %{num_rows: n} =
        Pg.query!(
          """
          SELECT 1 FROM coordinator_claims c
          WHERE c.kind = $1 AND c.key = $2 AND c.instance_id = $3 AND c.epoch = $4
            AND EXISTS (
              SELECT 1 FROM core_instances i
              WHERE i.id = c.instance_id AND i.heartbeat_at > now() - make_interval(secs => $5)
            )
          FOR SHARE OF c
          """,
          [kind, key, uuid(instance), epoch, Instance.lease_s()],
          log: false
        )

      if n == 0 do
        Logger.error(
          "coordinator fenced: another instance owns it now",
          claim_meta(kind, key, epoch, claim.org_id)
        )

        raise Lost, kind: kind, key: key, epoch: epoch
      end
    end

    :ok
  end

  @doc """
  `check!/0` in a transaction of its own: for before a process changes
  something that can't check for itself, such as a sandbox.
  """
  def check_now! do
    {:ok, :ok} = Repo.transact(fn -> {:ok, :ok} end)
    :ok
  end

  @doc "The coordinator's latest epoch, whether or not anyone holds it now, or nil."
  def epoch(kind, key),
    do: Repo.one(from c in Claim, where: c.kind == ^kind and c.key == ^key, select: c.epoch)

  @doc "The node of the live instance that holds the claim, or nil."
  def owner_node(kind, key) do
    name =
      Repo.one(
        from c in Claim,
          join: i in "core_instances",
          as: :i,
          on: i.id == c.instance_id,
          where: c.kind == ^kind and c.key == ^key,
          where: ^live(),
          select: i.node
      )

    name && String.to_atom(name)
  end

  @doc """
  A query condition: whether the instance bound as `i` is live. For joins
  from a claim to `core_instances`.
  """
  def live do
    dynamic(
      [i: i],
      i.heartbeat_at > fragment("now() - make_interval(secs => ?)", ^Instance.lease_s())
    )
  end

  @doc "The keys of `kind` that a live instance other than this one owns, across organizations: for sweeps."
  def owned_elsewhere(kind) do
    Repo.system(fn ->
      Repo.all(
        from c in Claim,
          join: i in "core_instances",
          as: :i,
          on: i.id == c.instance_id,
          where: c.kind == ^kind and c.instance_id != ^Instance.id(),
          where: ^live(),
          select: c.key
      )
    end)
    |> MapSet.new()
  end

  defp uuid(id), do: Ecto.UUID.dump!(id)

  defp claim_meta(kind, key, epoch, org_id),
    do: [org_id: org_id, claim: "#{kind}:#{key}", epoch: epoch, instance: Instance.id()]
end
