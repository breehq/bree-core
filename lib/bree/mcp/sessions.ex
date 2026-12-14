defmodule Bree.MCP.Sessions do
  @moduledoc """
  What this node remembers about MCP servers between calls: the protocol
  version each spoke, legacy sessions per server and credential, and tool
  lists a server said are private to the person who listed them. Losing it
  costs a handshake or a listing, nothing more.
  """
  use GenServer

  alias Bree.MCP.Server

  @table __MODULE__

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end

  @doc "The version the server last spoke, here or as recorded."
  def version(%Server{id: id, url: url, protocol_version: recorded}) do
    case :ets.lookup(@table, {:version, id, url}) do
      [{_, v}] -> v
      [] -> recorded
    end
  end

  def put_version(%Server{id: id, url: url}, v), do: :ets.insert(@table, {{:version, id, url}, v})

  def get(%Server{id: id, url: url}, key) do
    case :ets.lookup(@table, {:session, id, url, key}) do
      [{_, s}] -> s
      [] -> nil
    end
  end

  def put(%Server{id: id, url: url}, key, session),
    do: :ets.insert(@table, {{:session, id, url, key}, session})

  def drop(%Server{id: id, url: url}, key), do: :ets.delete(@table, {:session, id, url, key})

  @doc "A private tool list, while fresh."
  def tools(%Server{id: id}, principal_id) do
    now = System.system_time(:millisecond)

    case :ets.lookup(@table, {:tools, id, principal_id}) do
      [{_, tools, until}] when until > now -> tools
      _ -> nil
    end
  end

  @doc "Every fresh private tool list of the server, whoever it was listed for."
  def all_tools(%Server{id: id}) do
    now = System.system_time(:millisecond)

    :ets.select(@table, [
      {{{:tools, id, :_}, :"$1", :"$2"}, [{:>, :"$2", now}], [:"$1"]}
    ])
  end

  def put_tools(%Server{id: id}, principal_id, tools, ttl_ms),
    do:
      :ets.insert(
        @table,
        {{:tools, id, principal_id}, tools, System.system_time(:millisecond) + ttl_ms}
      )

  @doc "Forgets everything about a server, when it changes or goes."
  def forget(%Server{id: id}) do
    :ets.match_delete(@table, {{:version, id, :_}, :_})
    :ets.match_delete(@table, {{:session, id, :_, :_}, :_})
    :ets.match_delete(@table, {{:tools, id, :_}, :_, :_})
    :ok
  end
end
