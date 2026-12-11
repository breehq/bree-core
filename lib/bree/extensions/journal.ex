defmodule Bree.Extensions.Journal do
  @moduledoc """
  The effect journal (ADR 0030): each effect a handler asks for is recorded by
  its delivery and position, so a retried handler gets the recorded answer
  instead of acting twice. Bree's own effects are recorded in the transaction
  that performs them. Effects on other systems are recorded as pending before
  they're sent and completed with the answer; a retry that finds one pending
  is told the outcome is unknown.
  """

  import Ecto.Query
  alias Bree.Repo

  @doc "Whether any call of the delivery is journaled."
  def any?(delivery_id),
    do:
      Repo.exists?(
        from j in "extension_journal", where: j.delivery_id == type(^delivery_id, :binary_id)
      )

  @doc "How many calls the delivery journaled."
  def count(delivery_id),
    do:
      Repo.aggregate(
        from(j in "extension_journal", where: j.delivery_id == type(^delivery_id, :binary_id)),
        :count
      )

  @doc "The delivery's journaled calls, in order."
  def calls(delivery_id) do
    Repo.all(
      from j in "extension_journal",
        where: j.delivery_id == type(^delivery_id, :binary_id),
        order_by: j.seq,
        select: %{
          seq: j.seq,
          action: j.action,
          status: j.status,
          request: j.request,
          response: j.response
        }
    )
  end

  @doc """
  What's journaled at a position: `:none`, `{:done, response}` for the same
  request, `:pending` for the same request still in flight, or
  `:nondeterministic` when the request differs.
  """
  def lookup(delivery_id, seq, action, request) do
    hash = request_hash(action, request)

    case Repo.one(
           from j in "extension_journal",
             where: j.delivery_id == type(^delivery_id, :binary_id) and j.seq == ^seq,
             select: %{hash: j.request_hash, status: j.status, response: j.response}
         ) do
      nil -> :none
      %{hash: ^hash, status: "done", response: r} -> {:done, r}
      %{hash: ^hash, status: "pending"} -> :pending
      %{} -> :nondeterministic
    end
  end

  @doc """
  Claims a position for a call, as pending. Returns false when another
  request claimed it first: only one may act.
  """
  def claim(ctx, seq, action, request) do
    now = DateTime.utc_now()

    {n, _} =
      Repo.insert_all(
        "extension_journal",
        [
          %{
            org_id: Ecto.UUID.dump!(ctx.org_id),
            delivery_id: Ecto.UUID.dump!(ctx.delivery_id),
            seq: seq,
            extension_id: Ecto.UUID.dump!(ctx.extension.id),
            action: action,
            request_hash: request_hash(action, request),
            request: redact(request),
            status: "pending",
            response: nil,
            attempt: ctx.attempt,
            inserted_at: now,
            updated_at: now
          }
        ],
        on_conflict: :nothing,
        conflict_target: [:delivery_id, :seq]
      )

    n == 1
  end

  @doc "Forgets a call that didn't take effect, so a retry sends it again."
  def forget(ctx, seq) do
    Repo.delete_all(
      from j in "extension_journal",
        where: j.delivery_id == type(^ctx.delivery_id, :binary_id) and j.seq == ^seq
    )

    :ok
  end

  @doc "Completes a pending call with its response."
  def complete(ctx, seq, response) do
    Repo.update_all(
      from(j in "extension_journal",
        where: j.delivery_id == type(^ctx.delivery_id, :binary_id) and j.seq == ^seq
      ),
      set: [status: "done", response: response, updated_at: DateTime.utc_now()]
    )

    :ok
  end

  defp request_hash(action, request),
    do:
      :crypto.hash(:sha256, action <> "\n" <> Bree.Extensions.canonical(request))
      |> Base.encode16(case: :lower)

  # Request bodies may quote secrets' hosts' answers or long text; the hash keeps identity.
  defp redact(request) do
    json = Jason.encode!(request)

    if byte_size(json) > 20_000,
      do: %{"truncated" => true, "bytes" => byte_size(json)},
      else: request
  end
end
