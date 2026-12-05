defmodule Bree.Handoff do
  @moduledoc """
  Hands a coordinator to another node while it runs (ADR 0028), so a node
  that's stopping doesn't make its agents and threads start over.

  The coordinator stops what it's doing at a known point and offers its
  state, a plain map with a version `"v"`, to a successor: a live instance
  that isn't draining, the newest version first. The successor starts the
  coordinator in standby with that state, or declines it. Then the claim is
  moved in Postgres, which is what makes the successor the owner, and the
  successor is told to carry on.

  The state is a convenience. A successor that declines it, or that never
  hears it owns the claim, starts from the database, which is always right.

  A coordinator's module takes part with `adopt(key, state)`, which answers
  `:ok` or `:cold`, `activate(key, epoch)` and `start_cold(key)`.
  """
  require Logger
  alias Bree.{Claims, Instance}

  @call_ms 10_000

  @doc """
  Offers the calling coordinator to a successor. Returns `{:ok, node, gap_ms}`
  once the successor has carried on, the gap being how long nobody was
  attending; `{:cold, node}` when the successor declined the state, and the
  caller should give its claim up and call `cold/3`; or `:none` when there's
  nobody to hand it to.
  """
  def offer(module, key, %Claims.Claim{} = claim, state) do
    began = System.monotonic_time(:millisecond)

    case adopter(Instance.successors(), module, key, state) do
      :none ->
        :none

      {:cold, successor, why} ->
        Logger.info(
          "#{successor.node} starts the coordinator from the database: #{inspect(why)}",
          claim: "#{claim.kind}:#{claim.key}"
        )

        {:cold, successor.node}

      {:ok, successor} ->
        case Claims.transfer(claim, successor.id) do
          {:ok, epoch} ->
            # The successor carries on by itself if this never arrives.
            call(successor.node, module, :activate, [key, epoch])
            gap = System.monotonic_time(:millisecond) - began

            Logger.info("coordinator handed to #{successor.node} in #{gap} ms",
              claim: "#{claim.kind}:#{claim.key}",
              epoch: epoch,
              instance: successor.id
            )

            {:ok, successor.node, gap}

          :lost ->
            {:cold, successor.node}
        end
    end
  end

  # The first successor that takes the state. One that can't be reached is
  # passed over: its instance may be live in the database and gone in fact.
  defp adopter([], _module, _key, _state), do: :none

  defp adopter([successor | rest], module, key, state) do
    case call(successor.node, module, :adopt, [key, state]) do
      :ok ->
        {:ok, successor}

      {:unreachable, _, _} = why ->
        with :none <- adopter(rest, module, key, state), do: {:cold, successor, why}

      declined ->
        {:cold, successor, declined}
    end
  end

  @doc "Has `node` start the coordinator from the database, once the caller has given its claim up."
  def cold(node, module, key), do: :erpc.cast(node, module, :start_cold, [key])

  defp call(node, module, function, args) do
    :erpc.call(node, module, function, args, @call_ms)
  catch
    kind, reason -> {:unreachable, kind, reason}
  end
end
