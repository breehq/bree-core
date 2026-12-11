defmodule Bree.Extensions.TokenCache do
  @moduledoc "Short-lived provider tokens minted for extensions, kept until shortly before they expire."
  use GenServer

  @table __MODULE__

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

  @doc "Forgets every cached token."
  def clear, do: :ets.delete_all_objects(@table)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end
end
