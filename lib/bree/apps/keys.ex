defmodule Bree.Apps.Keys do
  @moduledoc """
  An app's public keys (ADR 0039): registered inline, or fetched from its
  `jwks_url` as other requests to registered servers are, and cached on the
  app. An unknown `kid` refetches at most once a minute across all nodes.
  """

  import Ecto.Query
  require Logger
  alias Bree.Repo
  alias Bree.Apps.App
  alias Bree.MCP.HTTP

  @private ~w(d p q dp dq qi oth k)
  @types ~w(RSA EC OKP)
  @max_keys 20
  @refetch_seconds 60
  @fresh_seconds 600
  @usable_seconds 3_600
  @timeout_ms 10_000

  @doc "Whether a JWKS holds only public keys that each have their own `kid`."
  def check(%{"keys" => [_ | _] = keys}) when length(keys) <= @max_keys do
    kids = for %{"kid" => kid} <- keys, do: kid

    cond do
      Enum.any?(keys, &private?/1) ->
        {:error, "jwks holds a private or symmetric key; give only public keys"}

      not Enum.all?(keys, &public?/1) ->
        {:error, "every key in jwks is an RSA, EC or OKP public key with a kid"}

      length(Enum.uniq(kids)) != length(kids) ->
        {:error, "two keys in jwks have the same kid"}

      true ->
        :ok
    end
  end

  def check(_), do: {:error, "jwks is an object with a list of 1 to #{@max_keys} keys"}

  @doc "The `kid` of each of the app's known keys."
  def ids(%App{} = app) do
    for %{"kid" => kid} <- entries(app.jwks || app.fetched_jwks), do: kid
  end

  @doc "The app's key with this `kid`, fetching if the cache is old or lacks it."
  def find(%App{jwks_url: nil} = app, kid), do: pick(app.jwks, kid)

  def find(%App{} = app, kid) do
    case pick(app.fetched_jwks, kid) do
      {:ok, key} ->
        if age(app) < @fresh_seconds, do: {:ok, key}, else: pick(refetch(app), kid)

      :error ->
        pick(refetch(app), kid)
    end
  end

  @doc "Fetches a newly registered or changed app's keys, so they can be listed."
  def prefetch(%App{jwks_url: nil} = app), do: app

  def prefetch(%App{} = app) do
    refetch(app)
    Repo.system(fn -> Repo.get!(App, app.id) end)
  end

  defp refetch(app) do
    with true <- claim(app),
         {:ok, jwks} <- fetch(app.jwks_url) do
      Repo.system(fn ->
        Repo.update_all(from(a in App, where: a.id == ^app.id and a.jwks_url == ^app.jwks_url),
          set: [fetched_jwks: jwks, jwks_fetched_at: DateTime.utc_now()]
        )
      end)

      jwks
    else
      false ->
        cached(app)

      {:error, why} ->
        Logger.warning("fetching the keys of app #{app.name} failed: #{why}")
        cached(app)
    end
  end

  defp cached(app), do: if(age(app) < @usable_seconds, do: app.fetched_jwks)

  defp age(%App{jwks_fetched_at: nil}), do: @usable_seconds
  defp age(%App{jwks_fetched_at: at}), do: DateTime.diff(DateTime.utc_now(), at)

  defp claim(app) do
    now = DateTime.utc_now()
    before = DateTime.add(now, -@refetch_seconds)

    Repo.system(fn ->
      {n, _} =
        Repo.update_all(
          from(a in App,
            where: a.id == ^app.id and (is_nil(a.jwks_tried_at) or a.jwks_tried_at <= ^before)
          ),
          set: [jwks_tried_at: now]
        )

      n == 1
    end)
  end

  defp fetch(url) do
    case HTTP.request(:get, url, [{"accept", "application/json"}], nil, @timeout_ms) do
      {:ok, %{status: 200, body: body}} ->
        case Jason.decode(body) do
          {:ok, %{"keys" => keys}} when is_list(keys) ->
            {:ok, %{"keys" => keys |> Enum.filter(&public?/1) |> Enum.take(@max_keys)}}

          _ ->
            {:error, "the answer isn't a key set"}
        end

      {:ok, %{status: status}} ->
        {:error, "it answered #{status}"}

      {:error, why} ->
        {:error, why}
    end
  end

  defp entries(%{"keys" => keys}), do: keys
  defp entries(_), do: []

  defp pick(jwks, kid) do
    case Enum.find(entries(jwks), &(&1["kid"] == kid)) do
      nil -> :error
      key -> {:ok, key}
    end
  end

  defp private?(%{} = key),
    do: key["kty"] == "oct" or Enum.any?(@private, &Map.has_key?(key, &1))

  defp private?(_), do: false

  defp public?(%{"kid" => kid, "kty" => kty} = key)
       when is_binary(kid) and kid != "" and kty in @types do
    not private?(key) and match?(%JOSE.JWK{}, JOSE.JWK.from_map(key))
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  defp public?(_), do: false
end
