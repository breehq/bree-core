defmodule Bree.Network.Allow do
  @moduledoc """
  The part every network rule shares (ADR 0033): hosts, ports and a mode.

    * `inspect` (default): HTTPS the egress gateway intercepts and checks per
      request; ports default to 443.
    * `passthrough`: TLS forwarded by its server name without decryption, for
      clients that pin certificates or speak something other than HTTP inside
      TLS; ports default to 443.
    * `http`: cleartext HTTP; ports default to 80.

  `*` alone opens every host, so it's accepted only with `open: true`.
  """

  alias Bree.Network.Host

  @modes ~w(inspect passthrough http)
  @max_hosts 256
  @max_ports 16

  def modes, do: @modes

  @doc "The default ports of a mode."
  def default_ports("http"), do: [80]
  def default_ports(_mode), do: [443]

  @doc """
  Validates and normalizes `%{"hosts", "ports", "mode"}`. Options: `open`,
  the caller's explicit consent to `*`; `star: :checked_later`, for a
  request whose `*` is decided elsewhere (a ceiling, an owner); `where`, what
  to call it in messages.
  """
  @spec normalize(map, keyword) :: {:ok, map} | {:error, String.t()}
  def normalize(allow, opts \\ []) do
    where = opts[:where] || "the rule"

    with {:ok, mode} <- mode(allow["mode"], where),
         {:ok, hosts} <- hosts(allow["hosts"], where),
         :ok <- open(hosts, opts[:open] == true, opts[:star] == :checked_later, where),
         :ok <- not_bree(hosts),
         {:ok, ports} <- ports(allow["ports"], mode, where) do
      {:ok, %{"hosts" => hosts, "ports" => ports, "mode" => mode}}
    end
  end

  defp mode(nil, _where), do: {:ok, "inspect"}
  defp mode(m, _where) when m in @modes, do: {:ok, m}

  defp mode(m, where),
    do: {:error, "#{where}'s mode is inspect, passthrough or http, not #{inspect(m)}"}

  defp hosts(list, where) when is_list(list) and list != [] do
    if length(list) > @max_hosts do
      {:error, "#{where} names more than #{@max_hosts} hosts"}
    else
      Enum.reduce_while(list, {:ok, []}, fn h, {:ok, acc} ->
        case Host.normalize(h) do
          {:ok, h} -> {:cont, {:ok, [h | acc]}}
          {:error, e} -> {:halt, {:error, e}}
        end
      end)
      |> then(fn
        {:ok, hs} -> {:ok, hs |> Enum.reverse() |> Enum.uniq()}
        e -> e
      end)
    end
  end

  defp hosts(_, where), do: {:error, "#{where} names at least one host"}

  defp open(_hosts, _open, true, _where), do: :ok

  defp open(hosts, open, false, where) do
    cond do
      "*" in hosts and not open ->
        {:error,
         "* opens every host, the cluster's internal names included; say so explicitly (--open, or \"open\": true) to allow it"}

      open and "*" not in hosts ->
        {:error, "#{where} says open, but doesn't name the host *"}

      true ->
        :ok
    end
  end

  # Bree's own destinations are written by the core and named by no rule.
  defp not_bree(hosts) do
    case Enum.find(hosts, &(&1 in bree_hosts())) do
      nil -> :ok
      host -> {:error, "#{host} is one of Bree's own destinations, which Bree allows itself"}
    end
  end

  @doc "The hosts Bree's own rules name: the model APIs and its gateways."
  def bree_hosts do
    config = Application.get_env(:bree, Bree.Agents.Provisioner, [])

    gateways =
      for key <- [:tool_gateway_url, :git_gateway_url], url = config[key], do: URI.parse(url).host

    Bree.Models.hosts() ++ gateways
  end

  defp ports(nil, mode, _where), do: {:ok, default_ports(mode)}
  defp ports([], mode, _where), do: {:ok, default_ports(mode)}

  defp ports(list, _mode, where) when is_list(list) do
    cond do
      not Enum.all?(list, &(is_integer(&1) and &1 in 1..65_535)) ->
        {:error, "#{where}'s ports are numbers from 1 to 65535"}

      length(Enum.uniq(list)) > @max_ports ->
        {:error, "#{where} names more than #{@max_ports} ports"}

      true ->
        {:ok, list |> Enum.uniq() |> Enum.sort()}
    end
  end

  defp ports(_, _mode, where), do: {:error, "#{where}'s ports are a list of numbers"}
end
