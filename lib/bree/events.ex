defmodule Bree.Events do
  @moduledoc """
  An organization's event stream (ADR 0030). An event is recorded in the
  transaction that records what caused it, and takes the next `seq` of its
  organization's stream under that stream's row lock, so `seq` is gap-free
  and in commit order. Recording an event owes its routing: the router job is
  enqueued in the same transaction.
  """

  require Logger
  import Ecto.Query
  alias Bree.{Jobs, Repo}
  alias Bree.Events.Event

  @header_allowlist ~w(x-github-event x-github-delivery x-github-hook-installation-target-type user-agent content-type)
  @max_payload_bytes 5_000_000
  @version 1

  @doc """
  Records an event for `org_id` inside the caller's transaction (it opens one
  when there's none). `attrs`: `source`, `type`, `action`, `payload`, and
  optionally `connector`, `source_delivery_id`, `resources`, `causation`,
  `headers`. Returns `{:ok, event}`, or `{:ok, :duplicate}` when the source's
  delivery id was recorded already.
  """
  @spec record(binary, map) :: {:ok, Event.t() | :duplicate} | {:error, term}
  def record(org_id, attrs) do
    payload = Map.fetch!(attrs, :payload)

    if byte_size(Jason.encode!(payload)) > @max_payload_bytes do
      {:error, :too_large}
    else
      Repo.transact(fn -> insert(org_id, attrs, payload) end)
    end
  end

  defp insert(org_id, attrs, payload) do
    if duplicate?(org_id, attrs) do
      {:ok, :duplicate}
    else
      seq = next_seq(org_id)
      resources = attrs[:resources] || %{}

      event =
        Repo.insert!(%Event{
          org_id: org_id,
          seq: seq,
          source: attrs.source,
          type: attrs.type,
          action: attrs[:action],
          connector: attrs[:connector],
          source_delivery_id: attrs[:source_delivery_id],
          resources: resources,
          repository_id: get_in(resources, ["repository", "bree_id"]),
          channel: get_in(resources, ["channel", "id"]),
          causation: attrs[:causation] || %{},
          headers: allowed_headers(attrs[:headers]),
          payload: payload,
          received_at: Bree.Clock.now()
        })

      Jobs.enqueue(Bree.Jobs.RouteEvents.for(org_id))
      {:ok, event}
    end
  end

  defp duplicate?(_org_id, %{source_delivery_id: nil}), do: false

  defp duplicate?(org_id, %{source_delivery_id: id} = attrs) when is_binary(id) do
    Repo.exists?(
      from e in Event,
        where:
          e.org_id == ^org_id and e.source == ^attrs.source and
            e.source_delivery_id == ^id and
            fragment("? IS NOT DISTINCT FROM ?", e.connector, ^attrs[:connector])
    )
  end

  defp duplicate?(_, _), do: false

  defp next_seq(org_id) do
    %{rows: [[seq]]} =
      Repo.query!(
        """
        INSERT INTO event_streams (org_id, seq) VALUES ($1, 1)
        ON CONFLICT (org_id) DO UPDATE SET seq = event_streams.seq + 1
        RETURNING seq
        """,
        [Ecto.UUID.dump!(org_id)]
      )

    seq
  end

  defp allowed_headers(nil), do: %{}

  defp allowed_headers(headers) do
    for {k, v} <- headers,
        k = String.downcase(to_string(k)),
        k in @header_allowlist,
        into: %{},
        do: {k, to_string(v)}
  end

  @doc "The event as the protocol sends it to an extension."
  @spec to_protocol(Event.t()) :: map
  def to_protocol(%Event{} = e) do
    %{
      "id" => e.id,
      "seq" => e.seq,
      "version" => @version,
      "source" => e.source,
      "type" => e.type,
      "action" => e.action,
      "connector" => e.connector && e.connector |> String.split("/", parts: 2) |> List.last(),
      "received_at" => DateTime.to_iso8601(e.received_at),
      "source_delivery_id" => e.source_delivery_id,
      "resources" => public_resources(e.resources),
      "causation" => causation(e.causation),
      "headers" => e.headers,
      "payload" => e.payload
    }
  end

  defp public_resources(resources) do
    Map.new(resources, fn {k, v} -> {k, Map.delete(v, "bree_id")} end)
  end

  defp causation(c) do
    Map.merge(
      %{
        "principal" => nil,
        "external" => nil,
        "task_id" => nil,
        "extension" => nil,
        "actor_id" => nil,
        "event_id" => nil,
        "hops" => 0
      },
      c
    )
  end

  @doc "A synthetic event map for deliveries with no stored event (timers, emits)."
  def synthetic(source, type, payload, opts \\ []) do
    %{
      "id" => nil,
      "seq" => nil,
      "version" => @version,
      "source" => source,
      "type" => type,
      "action" => nil,
      "connector" => nil,
      "received_at" => DateTime.to_iso8601(opts[:at] || Bree.Clock.now()),
      "source_delivery_id" => nil,
      "resources" => %{},
      "causation" => causation(opts[:causation] || %{}),
      "headers" => %{},
      "payload" => payload
    }
  end

  @doc "The organization's current last `seq`."
  def last_seq(org_id) do
    Repo.one(
      from s in "event_streams", where: s.org_id == type(^org_id, :binary_id), select: s.seq
    ) ||
      0
  end

  @doc "Deletes raw events received before `before`, in batches. Returns how many."
  def prune(before) do
    Repo.system(fn ->
      {n, _} =
        Repo.delete_all(
          from e in Event,
            where:
              e.id in subquery(
                from x in Event, where: x.received_at < ^before, select: x.id, limit: 5000
              )
        )

      n
    end)
  end
end
