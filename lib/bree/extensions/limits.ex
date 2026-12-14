defmodule Bree.Extensions.Limits do
  @moduledoc """
  Each extension's ceilings (ADR 0034): how many live (not done) workflow
  instances it may have, and how much state they may hold in all. The
  ceilings are the extension's own setting, which an owner changes; unset
  means the defaults. At 80% of either, owners are warned; at 100%, new
  workflow instances are refused and existing ones keep working. Each
  crossing is told once: the level is moved with a compare-and-set, and only
  the transaction that moves it tells.
  """

  require Logger
  import Ecto.Query
  alias Bree.{Audit, Repo, Scope}
  alias Bree.Extensions.{Extension, WorkflowInstance}

  @default_max_workflow_instances 10_000
  @default_max_state_bytes 100 * 1024 * 1024
  @warning 0.8
  @levels %{"ok" => 0, "warning" => 1, "reached" => 2}
  @max_instances_bound 1_000_000
  @state_bounds {1024 * 1024, 10 * 1024 * 1024 * 1024}

  def default_max_workflow_instances, do: @default_max_workflow_instances
  def default_max_state_bytes, do: @default_max_state_bytes

  @doc "The ceilings in effect for the extension."
  def effective(%Extension{} = e) do
    %{
      max_workflow_instances: e.max_workflow_instances || @default_max_workflow_instances,
      max_state_bytes: e.max_state_bytes || @default_max_state_bytes
    }
  end

  @doc "The extension's live workflow instances and the bytes of state they hold."
  def usage(%Extension{id: id}) do
    {live, bytes} =
      Repo.one(
        from a in WorkflowInstance,
          where: a.extension_id == ^id and a.status != "done",
          select: {count(a.id), coalesce(sum(a.state_bytes), 0)}
      )

    %{live: live, state_bytes: to_int(bytes)}
  end

  @doc "`ok`, `warning` (80% of either ceiling) or `reached` (100%)."
  def level(%{live: live, state_bytes: bytes}, limits) do
    ratio =
      max(live / limits.max_workflow_instances, bytes / limits.max_state_bytes)

    cond do
      ratio >= 1 -> "reached"
      ratio >= @warning -> "warning"
      true -> "ok"
    end
  end

  @doc "Why a new workflow instance of the extension would be refused now, or nil."
  def refusal(%Extension{} = e) do
    limits = effective(e)
    usage = usage(e)

    cond do
      usage.live >= limits.max_workflow_instances ->
        "#{e.name} has #{usage.live} workflow instances, its limit of #{limits.max_workflow_instances}; " <>
          "new ones are refused until some are done or an owner raises the limit"

      usage.state_bytes >= limits.max_state_bytes ->
        "#{e.name}'s workflow instances hold #{bytes_text(usage.state_bytes)} of state, its limit of " <>
          "#{bytes_text(limits.max_state_bytes)}; new ones are refused until some are done or an owner raises the limit"

      true ->
        nil
    end
  end

  @doc "Records a refused new workflow instance, and tells owners if the ceiling was only just reached."
  def refused(%Extension{} = e, type, key, reason) do
    Logger.warning("extension workflow instance refused: #{reason}",
      org_id: e.org_id,
      extension: e.name,
      workflow_instance_type: type,
      key: key
    )

    move(e, "reached", usage(e), effective(e))
    :ok
  end

  @doc "Moves every extension's level to where its usage is, telling owners of each rise."
  def check do
    usage =
      Repo.system(fn ->
        Repo.all(
          from a in WorkflowInstance,
            where: a.status != "done",
            group_by: a.extension_id,
            select: {a.extension_id, count(a.id), coalesce(sum(a.state_bytes), 0)}
        )
      end)
      |> Map.new(fn {id, n, bytes} -> {id, %{live: n, state_bytes: to_int(bytes)}} end)

    extensions =
      Repo.system(fn ->
        ids = Map.keys(usage)
        Repo.all(from e in Extension, where: e.id in ^ids or e.limit_level != "ok")
      end)

    for e <- extensions do
      u = usage[e.id] || %{live: 0, state_bytes: 0}
      limits = effective(e)
      Repo.with_org(e.org_id, fn -> move(e, level(u, limits), u, limits) end)
    end

    :ok
  end

  # Compare-and-set, so a crossing is told once whichever node sees it.
  defp move(%Extension{} = e, to, usage, limits) do
    current = Repo.one(from x in Extension, where: x.id == ^e.id, select: x.limit_level)

    if current != to do
      {n, _} =
        Repo.update_all(
          from(x in Extension, where: x.id == ^e.id and x.limit_level == ^current),
          set: [limit_level: to, updated_at: DateTime.utc_now()]
        )

      if n == 1 and @levels[to] > @levels[current], do: tell(e, to, usage, limits)

      if n == 1 and @levels[to] < @levels[current] do
        Logger.info("extension is back under its limits (#{to})",
          org_id: e.org_id,
          extension: e.name
        )
      end
    end

    :ok
  end

  defp tell(e, level, usage, limits) do
    action = if level == "reached", do: "extension.limit_reached", else: "extension.limit_warning"
    reason = describe(e, level, usage, limits)

    Audit.record!(e.org_id, action,
      principal_id: bree_principal(e.org_id),
      subject: e,
      outcome: if(level == "reached", do: "error", else: "ok"),
      data: %{
        reason: reason,
        live: usage.live,
        state_bytes: usage.state_bytes,
        max_workflow_instances: limits.max_workflow_instances,
        max_state_bytes: limits.max_state_bytes
      }
    )

    meta = [org_id: e.org_id, extension: e.name]
    if level == "reached", do: Logger.error(reason, meta), else: Logger.warning(reason, meta)
  end

  @doc "A sentence on how close the extension is to its ceilings."
  def describe(e, level, usage, limits) do
    counts =
      "#{usage.live} of #{limits.max_workflow_instances} workflow instances, " <>
        "#{bytes_text(usage.state_bytes)} of #{bytes_text(limits.max_state_bytes)} of state"

    case level do
      "reached" -> "#{e.name} reached its limits (#{counts}); new workflow instances are refused"
      "warning" -> "#{e.name} is at 80% of its limits (#{counts})"
      _ -> "#{e.name} uses #{counts}"
    end
  end

  @doc "Changes an extension's ceilings, for an owner. A nil value restores the default."
  def put(%Scope{org: org, principal: %{role: "owner"} = owner}, name, attrs) do
    with %Extension{} = e <- Repo.get_by(Extension, org_id: org.id, name: name),
         {:ok, changes} <- validate(attrs) do
      e = Repo.update!(Ecto.Changeset.change(e, changes))

      Audit.record!(org.id, "extension.limits_changed",
        principal_id: owner.id,
        subject: e,
        data: Map.merge(Map.new(changes), %{effective: effective(e)})
      )

      Logger.info("extension limits changed",
        org_id: org.id,
        extension: e.name,
        principal_id: owner.id
      )

      move(e, level(usage(e), effective(e)), usage(e), effective(e))
      {:ok, Repo.get!(Extension, e.id)}
    else
      nil -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  def put(_scope, _name, _attrs), do: {:error, :not_an_owner}

  defp validate(attrs) do
    {lo, hi} = @state_bounds

    Enum.reduce_while(
      [
        {"max_workflow_instances", :max_workflow_instances, 1, @max_instances_bound},
        {"max_state_bytes", :max_state_bytes, lo, hi}
      ],
      {:ok, []},
      fn {key, field, min, max}, {:ok, acc} ->
        case Map.fetch(attrs, key) do
          :error ->
            {:cont, {:ok, acc}}

          {:ok, nil} ->
            {:cont, {:ok, [{field, nil} | acc]}}

          {:ok, n} when is_integer(n) and n >= min and n <= max ->
            {:cont, {:ok, [{field, n} | acc]}}

          {:ok, _} ->
            {:halt, {:error, "#{key} must be a whole number from #{min} to #{max}, or null"}}
        end
      end
    )
    |> case do
      {:ok, []} -> {:error, "give max_workflow_instances or max_state_bytes"}
      other -> other
    end
  end

  @doc "Bytes in the largest unit that keeps them readable."
  def bytes_text(n) when n >= 1024 * 1024 * 1024,
    do: "#{Float.round(n / (1024 * 1024 * 1024), 1)} GB"

  def bytes_text(n) when n >= 1024 * 1024, do: "#{Float.round(n / (1024 * 1024), 1)} MB"
  def bytes_text(n) when n >= 1024, do: "#{Float.round(n / 1024, 1)} KB"
  def bytes_text(n), do: "#{n} bytes"

  defp bree_principal(org_id) do
    Repo.one(
      from p in Bree.Accounts.Principal,
        where: p.org_id == ^org_id and p.kind == "bree",
        select: p.id
    )
  end

  defp to_int(%Decimal{} = d), do: Decimal.to_integer(d)
  defp to_int(n), do: n
end
