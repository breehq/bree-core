defmodule Bree.Extensions.Connectors do
  @moduledoc """
  Extensions' inbound connectors (ADR 0030): `POST /hooks/<org>/<extension>/<name>`
  on the webhook listener. The connector's declared verification is checked
  with the organization's secret the extension was granted, before the body
  is read as data; a timestamp outside the tolerance is refused, and a
  source's delivery id is recorded once. A verified request becomes an event
  with source `connector`, seen only by its extension.
  """

  require Logger
  import Ecto.Query
  alias Bree.{Events, Repo}
  alias Bree.Extensions.{Conditions, Extension, Version}

  @rate_per_minute 600
  # Before a request is verified, only a flood is refused, so forged requests can't lock the real source out.
  @flood_per_minute 20_000

  @spec receive(String.t(), String.t(), String.t(), [{String.t(), String.t()}], binary) ::
          :ok | :duplicate | {:error, atom}
  def receive(org_slug, ext_name, name, headers, body) do
    with %{id: org_id} <- Bree.Accounts.get_organization_by_slug(org_slug) || {:error, :not_found},
         {:ok, ext, connector} <- connector(org_id, ext_name, name),
         :ok <- size(connector, body),
         :ok <- rate(org_id, ext, name, :unverified, @flood_per_minute),
         :ok <- verify(org_id, connector, headers, body),
         :ok <- rate(org_id, ext, name, :verified, @rate_per_minute),
         {:ok, payload} <- decode(body) do
      record(org_id, ext, connector, headers, payload, body)
    end
  end

  defp connector(org_id, ext_name, name) do
    Repo.with_org(org_id, fn ->
      with %Extension{status: "active", active_version_id: vid} = ext when vid != nil <-
             Repo.one(from e in Extension, where: e.org_id == ^org_id and e.name == ^ext_name),
           %Version{manifest: m} <- Repo.get(Version, vid),
           %{} = c <- Enum.find(m["connectors"] || [], &(&1["name"] == name)) do
        {:ok, ext, c}
      else
        _ -> {:error, :not_found}
      end
    end)
  end

  defp size(c, body),
    do: if(byte_size(body) <= c["max_bytes"], do: :ok, else: {:error, :too_large})

  # A fixed window per connector and node: enough to keep a flood off the database.
  defp rate(org_id, ext, name, kind, limit) do
    minute = div(System.system_time(:second), 60)
    n = Bree.Extensions.TokenCache.count({:connector, kind, org_id, ext.id, name}, minute)
    if n <= limit, do: :ok, else: {:error, :rate_limited}
  end

  @doc "Whether the request carries a valid signature for the connector."
  def verify(org_id, c, headers, body) do
    v = c["verify"]
    headers = Map.new(headers, fn {k, val} -> {String.downcase(k), val} end)

    with {:ok, secret, _} <-
           Repo.with_org(org_id, fn -> Bree.Secrets.reveal(org_id, c["secret"]) end) |> secret(),
         given when is_binary(given) <- headers[v["header"]] || {:error, :unsigned},
         {:ok, signed} <- signed_payload(v, headers, body) do
      expected = :crypto.mac(:hmac, String.to_existing_atom(v["algorithm"]), secret, signed)

      candidates =
        given |> String.split([",", " "], trim: true) |> Enum.map(&strip(&1, v["prefix"]))

      if Enum.any?(candidates, &matches?(&1, expected, v["encoding"])),
        do: :ok,
        else: {:error, :bad_signature}
    end
  end

  defp secret({:ok, value, secret}), do: {:ok, value, secret}
  defp secret(_), do: {:error, :no_secret}

  defp strip(sig, ""), do: sig
  defp strip(sig, prefix), do: String.replace_prefix(sig, prefix, "")

  defp matches?(given, expected, "hex"),
    do: Plug.Crypto.secure_compare(String.downcase(given), Base.encode16(expected, case: :lower))

  defp matches?(given, expected, "base64"),
    do: Plug.Crypto.secure_compare(given, Base.encode64(expected))

  defp signed_payload(%{"signed" => "{body}"}, _headers, body), do: {:ok, body}

  defp signed_payload(
         %{"signed" => template, "timestamp_header" => th, "tolerance_s" => tol},
         headers,
         body
       ) do
    with ts when is_binary(ts) <- headers[th] || {:error, :unsigned},
         {n, ""} <- Integer.parse(ts) || {:error, :bad_timestamp},
         n = if(n > 10_000_000_000, do: div(n, 1000), else: n),
         true <- abs(System.system_time(:second) - n) <= tol || {:error, :stale_timestamp} do
      {:ok, template |> String.replace("{timestamp}", ts) |> String.replace("{body}", body)}
    else
      {:error, _} = e -> e
      _ -> {:error, :bad_timestamp}
    end
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, %{} = payload} -> {:ok, payload}
      _ -> {:error, :malformed}
    end
  end

  defp record(org_id, ext, c, headers, payload, body) do
    headers = Map.new(headers, fn {k, v} -> {String.downcase(k), v} end)
    type = locate(c["type"], headers, payload) || "event"
    action = locate(c["action"], headers, payload)
    delivery_id = delivery_id(c, headers, payload, body)

    Repo.with_org(org_id, fn ->
      case Events.record(org_id, %{
             source: "connector",
             connector: ext.name <> "/" <> c["name"],
             type: to_string(type),
             action: action && to_string(action),
             source_delivery_id: delivery_id && to_string(delivery_id),
             causation: %{"principal" => nil, "hops" => 0},
             payload: payload
           }) do
        {:ok, :duplicate} -> :duplicate
        {:ok, _event} -> :ok
        {:error, e} -> {:error, e}
      end
    end)
  end

  # What a delivery is recognized by must be signed: a header the signature
  # doesn't cover could be changed to replay a captured request.
  defp delivery_id(
         %{"delivery_id" => %{"header" => _}, "verify" => %{"signed" => "{body}"}},
         _headers,
         _payload,
         body
       ),
       do: "body:" <> (:crypto.hash(:sha256, body) |> Base.encode16(case: :lower))

  defp delivery_id(c, headers, payload, _body), do: locate(c["delivery_id"], headers, payload)

  defp locate(nil, _headers, _payload), do: nil
  defp locate(%{"header" => h}, headers, _payload), do: headers[h]

  defp locate(%{"path" => p}, _headers, payload) do
    case Conditions.values(%{"payload" => payload}, p) do
      [v | _] when is_binary(v) or is_integer(v) -> v
      _ -> nil
    end
  end
end
