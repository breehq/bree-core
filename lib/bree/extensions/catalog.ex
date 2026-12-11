defmodule Bree.Extensions.Catalog do
  @moduledoc """
  What an author, usually an agent, needs to write an extension against real
  events (ADR 0030): the event types the organization receives, the shape of
  their payloads, and redacted samples. Only events the asking principal may
  see: about repositories they can read; connector and Slack events only for
  owners.
  """

  import Ecto.Query
  alias Bree.{Git, Repo}
  alias Bree.Accounts.Principal
  alias Bree.Events
  alias Bree.Events.Event

  @string_limit 120
  @redacted ~r/(gh[pousr]_[A-Za-z0-9]{20,}|xox[abprs]-[A-Za-z0-9-]+|sk-[A-Za-z0-9-_]{20,}|[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})/

  @doc "The event types seen in the kept window, with counts and actions, that `principal` may see."
  def types(org_id, %Principal{} = principal) do
    visible = visible_repositories(org_id, principal)

    from(e in Event,
      where: e.org_id == ^org_id,
      group_by: [e.source, e.type, e.action, e.connector, e.repository_id],
      select: %{
        source: e.source,
        type: e.type,
        action: e.action,
        connector: e.connector,
        repository_id: e.repository_id,
        count: count(e.id),
        last: max(e.received_at)
      }
    )
    |> Repo.all()
    |> Enum.filter(&visible?(&1, visible, principal))
    |> Enum.group_by(&{&1.source, &1.type, connector_name(&1.connector)})
    |> Enum.map(fn {{source, type, connector}, rows} ->
      %{
        "source" => source,
        "type" => type,
        "connector" => connector,
        "actions" =>
          rows |> Enum.map(& &1.action) |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.sort(),
        "count" => Enum.sum(Enum.map(rows, & &1.count)),
        "last" => rows |> Enum.map(& &1.last) |> Enum.max(DateTime) |> DateTime.to_iso8601()
      }
    end)
    |> Enum.sort_by(&{&1["source"], &1["type"]})
  end

  @doc """
  Recent events of a type, as extensions receive them, with strings cut short
  and anything that looks like a credential or an email address replaced.
  `limit` is at most 5.
  """
  def samples(org_id, %Principal{} = principal, source, type, opts \\ []) do
    visible = visible_repositories(org_id, principal)
    limit = min(opts[:limit] || 3, 5)

    from(e in Event,
      where: e.org_id == ^org_id and e.source == ^source and e.type == ^type,
      order_by: [desc: e.seq],
      limit: 50
    )
    |> then(fn q -> if opts[:action], do: where(q, [e], e.action == ^opts[:action]), else: q end)
    |> Repo.all()
    |> Enum.filter(
      &visible?(%{source: &1.source, repository_id: &1.repository_id}, visible, principal)
    )
    |> Enum.take(limit)
    |> Enum.map(&(Events.to_protocol(&1) |> redact()))
  end

  @doc "The keys of a payload, as dotted paths with their JSON types: what an author can match on."
  def shape(org_id, principal, source, type) do
    case samples(org_id, principal, source, type, limit: 5) do
      [] ->
        []

      samples ->
        samples
        |> Enum.flat_map(&paths(&1["payload"], ""))
        |> Enum.uniq()
        |> Enum.sort()
        |> Enum.take(400)
    end
  end

  defp paths(%{} = m, prefix) do
    Enum.flat_map(m, fn {k, v} ->
      path = if prefix == "", do: k, else: prefix <> "." <> k
      [{path, kind(v)} | paths(v, path)]
    end)
  end

  defp paths([first | _], prefix), do: paths(first, prefix <> "[]")
  defp paths(_, _), do: []

  defp kind(v) when is_map(v), do: "object"
  defp kind(v) when is_list(v), do: "array"
  defp kind(v) when is_binary(v), do: "string"
  defp kind(v) when is_boolean(v), do: "boolean"
  defp kind(v) when is_number(v), do: "number"
  defp kind(nil), do: "null"

  defp redact(%{} = m), do: Map.new(m, fn {k, v} -> {k, redact(v)} end)
  defp redact(l) when is_list(l), do: l |> Enum.take(5) |> Enum.map(&redact/1)

  defp redact(s) when is_binary(s) do
    s = Regex.replace(@redacted, s, "[redacted]")
    if String.length(s) > @string_limit, do: String.slice(s, 0, @string_limit) <> "…", else: s
  end

  defp redact(v), do: v

  defp connector_name(nil), do: nil
  defp connector_name(c), do: c |> String.split("/", parts: 2) |> List.last()

  defp visible?(%{source: source}, _visible, %Principal{role: role})
       when source in ["connector", "slack"],
       do: role == "owner"

  defp visible?(%{repository_id: nil}, _visible, %Principal{role: role}), do: role == "owner"
  defp visible?(%{repository_id: id}, visible, _principal), do: MapSet.member?(visible, id)

  # The repositories the principal can read: an owner all, a member by their linked account.
  defp visible_repositories(org_id, %Principal{} = principal) do
    repos = Git.list_repositories(org_id)

    if principal.role == "owner" or principal.kind in ["bree"],
      do: MapSet.new(repos, & &1.id),
      else:
        repos |> Enum.filter(&(Git.check_readable(&1, principal) == :ok)) |> MapSet.new(& &1.id)
  end
end
