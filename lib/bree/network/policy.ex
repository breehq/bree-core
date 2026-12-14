defmodule Bree.Network.Policy do
  @moduledoc """
  Composes an agent's egress rules from its sources (ADR 0033).

  `fixed` rules, Bree's own and secrets', are written as they are. `plain`
  allows follow, in precedence order. Substrate refuses two rules on the same
  host pattern and port, so each `{pattern, port}` is written once, by the
  first source that names it; a later source naming it again is listed as
  shadowed, with the source that won. Different patterns never conflict: the
  gateway decides by the most specific one.
  """

  @max_rules 256
  @max_hostnames 256

  @type source :: map
  @type allow :: %{hosts: [String.t()], ports: [pos_integer], mode: String.t()}

  @doc """
  `{:ok, %{rules, entries, shadowed}}`: the Substrate rules, each source's
  entry for showing, and what was shadowed. Or `{:error, message}` when the
  policy would exceed what Substrate accepts.
  """
  @spec compose([{source, map}], [{source, allow}]) :: {:ok, map} | {:error, String.t()}
  def compose(fixed, plain) do
    claimed =
      for {source, rule} <- fixed, key <- keys(rule), reduce: %{} do
        acc -> Map.put_new(acc, key, source)
      end

    {owners, shadowed} =
      for {source, a} <- plain, h <- a.hosts, p <- a.ports, reduce: {claimed, []} do
        {owners, shadowed} ->
          case owners do
            %{{^h, ^p} => by} ->
              {owners, [%{host: h, port: p, source: source, by: owner(by)} | shadowed]}

            _ ->
              {Map.put(owners, {h, p}, {source, a.mode}), shadowed}
          end
      end

    plain_rules =
      owners
      |> Enum.flat_map(fn
        {{h, p}, {_source, mode}} -> [{mode, h, p}]
        _fixed -> []
      end)
      |> group()

    rules = Enum.map(fixed, &elem(&1, 1)) ++ plain_rules

    entries =
      Enum.map(fixed, fn {source, rule} -> fixed_entry(source, rule) end) ++
        Enum.map(plain, fn {source, a} ->
          %{source: source, hosts: a.hosts, ports: a.ports, mode: a.mode, credential: false}
        end)

    if length(rules) > @max_rules,
      do:
        {:error,
         "the egress policy would have #{length(rules)} rules, more than the #{@max_rules} Substrate accepts; merge baseline rules or narrow the environment's requests"},
      else: {:ok, %{rules: rules, entries: entries, shadowed: Enum.reverse(shadowed)}}
  end

  defp owner({source, _mode}), do: source
  defp owner(source), do: source

  # Hosts with the same mode and ports share a rule.
  defp group(triples) do
    triples
    |> Enum.group_by(fn {mode, _h, _p} -> mode end)
    |> Enum.sort()
    |> Enum.flat_map(fn {mode, ts} ->
      ts
      |> Enum.group_by(fn {_, h, _} -> h end, fn {_, _, p} -> p end)
      |> Enum.group_by(fn {_h, ports} -> Enum.sort(ports) end, fn {h, _} -> h end)
      |> Enum.sort()
      |> Enum.flat_map(fn {ports, hosts} ->
        hosts
        |> Enum.sort()
        |> Enum.chunk_every(@max_hostnames)
        |> Enum.flat_map(&rules_for(mode, &1, ports))
      end)
    end)
  end

  # Substrate takes at most 16 ports per rule.
  defp rules_for(mode, hosts, ports) do
    for chunk <- Enum.chunk_every(ports, 16), do: rule(mode, hosts, chunk)
  end

  defp rule("inspect", hosts, ports), do: %{https: %{hostnames: hosts, ports: ports}}

  defp rule("passthrough", hosts, ports),
    do: %{tls_passthrough: %{hostnames: hosts, ports: ports}}

  defp rule("http", hosts, ports), do: %{http: %{hostnames: hosts, ports: ports}}

  @doc "The `{pattern, port}` pairs a Substrate rule decides, with its defaults applied."
  def keys(rule) do
    {kind, r} = Enum.at(Map.to_list(rule), 0)

    ports =
      case r[:ports] do
        nil -> default_ports(kind)
        :all -> [:all]
        ps -> ps
      end

    for h <- r.hostnames, p <- ports, do: {h, p}
  end

  defp default_ports(:http), do: [80]
  defp default_ports(_), do: [443]

  defp fixed_entry(source, rule) do
    {kind, r} = Enum.at(Map.to_list(rule), 0)

    %{
      source: source,
      hosts: r.hostnames,
      ports: r[:ports] || default_ports(kind),
      mode: mode(kind),
      credential: match?(%{effects: %{replace_headers: [_ | _]}}, r)
    }
  end

  defp mode(:https), do: "inspect"
  defp mode(:tls_passthrough), do: "passthrough"
  defp mode(:http), do: "http"

  @doc "Whether `{host, port}` is allowed by the composed entries, exactly or by a covering pattern."
  def allows?(entries, host, port) do
    Enum.any?(entries, fn e ->
      (e.ports == :all or port in e.ports) and Bree.Network.Host.covered?(e.hosts, host)
    end)
  end
end
