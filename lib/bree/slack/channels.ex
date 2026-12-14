defmodule Bree.Slack.Channels do
  @moduledoc """
  The channels of an organization's Slack workspace (ADR 0024): how people and
  agents find a channel's id by its name, and the names approvals show for the
  ids extensions declare. Listed with `conversations.list`, without archived
  channels, and kept for a few minutes per workspace on each node.

  Private channels are those Bree's bot is in. One is listed to a person only
  when they're in it too, through the Slack account they linked.
  """
  use GenServer
  require Logger

  import Ecto.Query
  alias Bree.{Repo, Scope, Slack}
  alias Bree.Slack.{API, Connection}

  @table __MODULE__
  @fresh_ms :timer.minutes(5)
  @failed_ms :timer.minutes(1)

  @type channel :: %{id: String.t(), name: String.t(), private: boolean, bree_member: boolean}

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end

  @doc """
  The workspace's channels the scope's principal may see, by name. `name`
  keeps those whose name contains it, ignoring case and a leading `#`.
  `{:error, {:no_workspace, message}}` when the organization hasn't exactly
  one workspace connected.
  """
  @spec list(Scope.t(), keyword) ::
          {:ok, [channel]} | {:error, String.t() | {:no_workspace, String.t()}}
  def list(%Scope{} = scope, opts \\ []) do
    with {:ok, connection} <- workspace(scope),
         {:ok, channels} <- channels(connection) do
      wanted = opts[:name] |> to_string() |> String.trim() |> String.trim_leading("#")
      wanted = String.downcase(wanted)
      viewer = Slack.linked_user(connection, scope.principal)

      {:ok,
       Enum.filter(channels, fn c ->
         (wanted == "" or String.contains?(String.downcase(c.name), wanted)) and
           (not c.private or in_channel?(connection, c.id, viewer))
       end)}
    end
  end

  defp workspace(scope) do
    case Slack.only_connection(scope) do
      {:ok, connection} -> {:ok, connection}
      {:error, message} -> {:error, {:no_workspace, message}}
    end
  end

  @doc """
  A function that names a channel id as `#name (id)` from the organization's
  workspace, or leaves the id when it can't. Slack is asked only when there
  are ids to name, and at most once per workspace every few minutes.
  """
  @spec labeler(Ecto.UUID.t(), [String.t()]) :: (String.t() -> String.t())
  def labeler(_org_id, []), do: & &1

  def labeler(org_id, _ids) do
    names =
      from(c in Connection, where: c.org_id == ^org_id and c.status == "active")
      |> Repo.all()
      |> Enum.flat_map(fn connection ->
        case channels(connection) do
          {:ok, list} -> list
          {:error, _} -> []
        end
      end)
      |> Map.new(&{&1.id, &1.name})

    fn id ->
      case names do
        %{^id => name} -> "##{name} (#{id})"
        _ -> id
      end
    end
  end

  @doc "Forgets every workspace's channels."
  def clear, do: :ets.delete_all_objects(@table)

  @doc "The workspace's unarchived channels that Bree can see, from the cache when it's fresh."
  @spec channels(Connection.t()) :: {:ok, [channel]} | {:error, String.t()}
  def channels(%Connection{} = connection) do
    cached({:channels, connection.team_id}, fn -> fetch(connection) end)
  end

  defp in_channel?(_connection, _channel, nil), do: false

  defp in_channel?(connection, channel, user) do
    case cached({:members, connection.team_id, channel}, fn -> members(connection, channel) end) do
      {:ok, members} -> user in members
      {:error, _} -> false
    end
  end

  defp cached(key, load) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, key) do
      [{^key, {:ok, _} = result, at}] when now - at < @fresh_ms ->
        result

      [{^key, {:error, _} = result, at}] when now - at < @failed_ms ->
        result

      _ ->
        result = load.()
        :ets.insert(@table, {key, result, now})
        result
    end
  end

  defp fetch(connection) do
    with {:ok, token} <- Slack.bot_token(connection) do
      page(connection, token, nil, [])
    end
    |> logged(connection, "listing channels")
  end

  defp page(connection, token, cursor, acc) do
    params = %{
      types: "public_channel,private_channel",
      exclude_archived: true,
      limit: 1000,
      cursor: cursor
    }

    case API.call(token, "conversations.list", params) do
      {:ok, body} ->
        acc =
          acc ++
            for c <- body["channels"] || [],
                is_binary(c["id"]) and is_binary(c["name"]),
                do: %{
                  id: c["id"],
                  name: c["name"],
                  private: c["is_private"] == true,
                  bree_member: c["is_member"] == true
                }

        case get_in(body, ["response_metadata", "next_cursor"]) do
          next when next in [nil, ""] -> {:ok, Enum.sort_by(acc, & &1.name)}
          next -> page(connection, token, next, acc)
        end

      {:error, e} ->
        {:error, explain(e)}
    end
  end

  defp members(connection, channel) do
    with {:ok, token} <- Slack.bot_token(connection) do
      members(token, channel, nil, [])
    end
    |> logged(connection, "listing a private channel's members")
  end

  defp members(token, channel, cursor, acc) do
    case API.call(token, "conversations.members", %{
           channel: channel,
           limit: 1000,
           cursor: cursor
         }) do
      {:ok, body} ->
        acc = acc ++ (body["members"] || [])

        case get_in(body, ["response_metadata", "next_cursor"]) do
          next when next in [nil, ""] -> {:ok, acc}
          next -> members(token, channel, next, acc)
        end

      {:error, e} ->
        {:error, explain(e)}
    end
  end

  defp logged({:ok, _} = ok, _connection, _what), do: ok

  defp logged({:error, message} = error, connection, what) do
    Logger.warning("slack #{what} failed: #{message}",
      org_id: connection.org_id,
      team_id: connection.team_id
    )

    error
  end

  @doc "What to tell a person when Slack refuses, naming a missing scope and how to add it."
  def explain("missing_scope: " <> scope) do
    "Bree's Slack app lacks the #{scope} scope. An instance admin adds it with " <>
      "bree slack app update, then an owner approves it for the workspace with bree slack connect"
  end

  def explain({:rate_limited, s}), do: "Slack is rate limiting Bree; try again in #{s}s"
  def explain(message) when is_binary(message), do: "Slack refused: #{message}"
end
