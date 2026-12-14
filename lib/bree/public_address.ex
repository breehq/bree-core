defmodule Bree.PublicAddress do
  @moduledoc """
  Resolving a host the core is about to call on someone's behalf, once, to an
  address the request is then pinned to, so a name can't be pointed inside
  the network between the check and the call. Private, loopback, link-local
  and multicast addresses are refused unless the caller allows them.
  """

  @doc "The address to connect to (bracketed when IPv6), or `{:error, why}`."
  @spec resolve(String.t(), boolean) :: {:ok, String.t()} | {:error, :unresolved | :private}
  def resolve(host, allow_private) do
    addrs =
      case :inet.parse_address(String.to_charlist(host)) do
        {:ok, ip} ->
          [ip]

        {:error, _} ->
          Enum.flat_map([:inet, :inet6], fn family ->
            case :inet.getaddrs(String.to_charlist(host), family) do
              {:ok, list} -> list
              {:error, _} -> []
            end
          end)
      end

    cond do
      addrs == [] ->
        {:error, :unresolved}

      Enum.any?(addrs, &private?/1) and not allow_private ->
        {:error, :private}

      true ->
        {:ok,
         addrs |> Enum.sort_by(&tuple_size/1) |> hd() |> :inet.ntoa() |> to_string() |> bracket()}
    end
  end

  defp bracket(ip), do: if(String.contains?(ip, ":"), do: "[" <> ip <> "]", else: ip)

  @doc "Whether an address is one a public host must not resolve to."
  def private?({10, _, _, _}), do: true
  def private?({127, _, _, _}), do: true
  def private?({169, 254, _, _}), do: true
  def private?({172, b, _, _}) when b in 16..31, do: true
  def private?({192, 168, _, _}), do: true
  def private?({192, 0, 0, _}), do: true
  def private?({198, b, _, _}) when b in 18..19, do: true
  def private?({100, b, _, _}) when b in 64..127, do: true
  def private?({0, _, _, _}), do: true
  def private?({a, _, _, _}) when a >= 224, do: true
  def private?({0, 0, 0, 0, 0, 0, 0, _}), do: true
  def private?({0, 0, 0, 0, 0, 0xFFFF, _, _}), do: true

  def private?({a, _, _, _, _, _, _, _}) when a in 0xFC00..0xFDFF or a in 0xFE80..0xFEBF,
    do: true

  def private?({a, _, _, _, _, _, _, _}) when a >= 0xFF00, do: true
  def private?(_), do: false
end
