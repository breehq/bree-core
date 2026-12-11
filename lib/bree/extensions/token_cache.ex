defmodule Bree.Extensions.TokenCache do
  @moduledoc "Short-lived provider tokens minted for extensions, kept until shortly before they expire, and rate counters."
  use GenServer

  @table __MODULE__
  @rates Bree.Extensions.Rates

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The cached token for `key`, or a new one from `mint`, which returns `{:ok, token, expires_at}`."
  def fetch(key, mint) do
    now = DateTime.utc_now()

    case :ets.lookup(@table, key) do
      [{^key, token, expires}] ->
        if DateTime.after?(expires, now), do: {:ok, token}, else: mint_and_store(key, mint)

      [] ->
        mint_and_store(key, mint)
    end
  end

  defp mint_and_store(key, mint) do
    case mint.() do
      {:ok, token, expires} ->
        :ets.insert(@table, {key, token, expires})
        {:ok, token}

      {:error, _} = e ->
        e
    end
  end

  @doc "Counts one more for `key` in window `window`; returns the count. Older windows are dropped."
  def count(key, window) do
    n = :ets.update_counter(@rates, {key, window}, 1, {{key, window}, 0})

    if n == 1,
      do: :ets.select_delete(@rates, [{{{key, :"$1"}, :_}, [{:<, :"$1", window}], [true]}])

    n
  end

  @doc "Forgets every cached token."
  def clear, do: :ets.delete_all_objects(@table)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    :ets.new(@rates, [:named_table, :public, :set, write_concurrency: true])
    {:ok, nil}
  end
end
