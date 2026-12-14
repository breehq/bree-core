defmodule Bree.Extensions.Actions.HTTP do
  @moduledoc """
  `http.request`: another system's API, with an organization secret added by
  the core (ADR 0030). Two decisions allow it: the extension's approved
  permissions name the secret and the host, and the secret's own grant lets
  extensions send it to that host, as a header or basic auth. HTTPS only, no
  redirects; the host is resolved once and the request pinned to that
  address, which must be public. Bodies are bounded; an answer that echoes
  the secret is withheld. The secret never reaches the worker.
  """

  alias Bree.Extensions.Fetch
  alias Bree.Secrets

  @methods ~w(GET POST PUT PATCH DELETE)
  @max_body 1_000_000
  @timeout 20_000

  def request(ctx, args) do
    method = String.upcase(to_string(args["method"] || "GET"))

    with :ok <-
           check(method in @methods, "invalid", "method is one of #{Enum.join(@methods, ", ")}"),
         {:ok, uri} <- url(args["url"]),
         {:ok, injected, secret_value} <- secret(ctx, args["secret"], uri),
         {:ok, target, connect} <- target(uri),
         {:ok, headers} <- headers(args["headers"]),
         {:ok, body} <- body(args["body"]) do
      send_request(
        ctx,
        method,
        uri,
        target,
        connect,
        headers ++ injected,
        body,
        args,
        secret_value
      )
    end
  end

  defp url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: h, userinfo: nil} = uri when is_binary(h) and h != "" ->
        {:ok, uri}

      %URI{scheme: "http", host: h, userinfo: nil} = uri when is_binary(h) and h != "" ->
        if insecure_allowed?(), do: {:ok, uri}, else: {:error, "denied", "only https URLs"}

      _ ->
        {:error, "invalid", "url must be an https URL without credentials in it"}
    end
  end

  defp url(_), do: {:error, "invalid", "url is required"}

  defp secret(_ctx, nil, _uri),
    do:
      {:error, "denied",
       "http.request needs a secret the extension was granted, for one of its hosts"}

  defp secret(ctx, name, %URI{host: host, port: port}) when is_binary(name) do
    declared = Enum.find(ctx.version.permissions["secrets"], &(&1["name"] == name))
    host_port = if port in [80, 443], do: host, else: "#{host}:#{port}"

    cond do
      declared == nil ->
        {:error, "denied", "secret #{name} isn't among the extension's approved secrets"}

      host not in declared["hosts"] and host_port not in declared["hosts"] ->
        {:error, "denied",
         "secret #{name} is approved for #{Enum.join(declared["hosts"], ", ")}, not #{host}"}

      true ->
        case Secrets.reveal(ctx.org_id, name) do
          {:ok, value, secret} -> injection(name, secret.grant, host, value)
          {:error, :not_found} -> {:error, "not_found", "the organization has no secret #{name}"}
          {:error, _} -> {:error, "failed", "secret #{name} couldn't be read"}
        end
    end
  end

  # How the secret's own grant sends it to this host, if it lets extensions.
  defp injection(name, grant, host, value) do
    rule =
      (grant || %{})
      |> Map.get("egress")
      |> List.wrap()
      |> Enum.find(fn r ->
        "extensions" in List.wrap(r["for"]) and
          Enum.any?(List.wrap(r["hosts"]), &host_matches?(&1, host))
      end)

    case rule do
      %{"username" => user} ->
        {:ok, [{"authorization", "Basic " <> Base.encode64(user <> ":" <> value)}], value}

      %{"header" => h} = r ->
        {:ok, [{String.downcase(h), (r["prefix"] || "") <> value}], value}

      nil ->
        {:error, "denied",
         "secret #{name}'s grant doesn't let extensions send it to #{host}; an owner can add it: bree secrets grant #{name} with egress for extensions"}
    end
  end

  defp host_matches?("*." <> suffix, host), do: String.ends_with?(host, "." <> suffix)
  defp host_matches?(pattern, host), do: pattern == host

  # The request goes to one checked address; the operator may map a host to another (tests reach their fakes so).
  defp target(%URI{host: host} = uri) do
    case (Application.get_env(:bree, __MODULE__, [])[:upstreams] || %{})[host] do
      nil ->
        with {:ok, ip} <- public_address(host) do
          {:ok, %{uri | host: ip}, [hostname: host]}
        end

      base ->
        upstream = URI.parse(base)
        {:ok, %{uri | scheme: upstream.scheme, host: upstream.host, port: upstream.port}, []}
    end
  end

  defp public_address(host) do
    addrs =
      Enum.flat_map([:inet, :inet6], fn family ->
        case :inet.getaddrs(String.to_charlist(host), family) do
          {:ok, list} -> list
          {:error, _} -> []
        end
      end)

    cond do
      addrs == [] ->
        {:error, "failed", "#{host} doesn't resolve"}

      Enum.any?(addrs, &private?/1) and not private_allowed?() ->
        {:error, "denied", "#{host} resolves to a private address"}

      true ->
        {:ok,
         addrs |> Enum.sort_by(&tuple_size/1) |> hd() |> :inet.ntoa() |> to_string() |> bracket()}
    end
  end

  defp bracket(ip), do: if(String.contains?(ip, ":"), do: "[" <> ip <> "]", else: ip)

  defp private?({10, _, _, _}), do: true
  defp private?({127, _, _, _}), do: true
  defp private?({169, 254, _, _}), do: true
  defp private?({172, b, _, _}) when b in 16..31, do: true
  defp private?({192, 168, _, _}), do: true
  defp private?({192, 0, 0, _}), do: true
  defp private?({198, b, _, _}) when b in 18..19, do: true
  defp private?({100, b, _, _}) when b in 64..127, do: true
  defp private?({0, _, _, _}), do: true
  defp private?({a, _, _, _}) when a >= 224, do: true
  defp private?({0, 0, 0, 0, 0, 0, 0, _}), do: true
  defp private?({0, 0, 0, 0, 0, 0xFFFF, _, _}), do: true

  defp private?({a, _, _, _, _, _, _, _}) when a in 0xFC00..0xFDFF or a in 0xFE80..0xFEBF,
    do: true

  defp private?({a, _, _, _, _, _, _, _}) when a >= 0xFF00, do: true
  defp private?(_), do: false

  @refused_headers ~w(authorization host content-length cookie proxy-authorization transfer-encoding connection)

  defp headers(nil), do: {:ok, []}

  defp headers(%{} = h) do
    if Enum.all?(h, fn {_, v} -> is_binary(v) end) do
      list = for {k, v} <- h, do: {String.downcase(k), v}

      case Enum.find(list, fn {k, _} -> k in @refused_headers end) do
        nil -> {:ok, list}
        {k, _} -> {:error, "denied", "the #{k} header is set by the core"}
      end
    else
      {:error, "invalid", "header values are strings"}
    end
  end

  defp headers(_), do: {:error, "invalid", "headers is an object"}

  defp body(nil), do: {:ok, []}
  defp body(b) when is_map(b) or is_list(b), do: {:ok, [json: b]}
  defp body(b) when is_binary(b), do: {:ok, [body: b]}
  defp body(_), do: {:error, "invalid", "body is an object, a list or text"}

  defp send_request(ctx, method, uri, target, connect, headers, body, args, secret_value) do
    opts =
      [
        method: method |> String.downcase() |> String.to_existing_atom(),
        url: URI.to_string(target),
        headers: headers ++ [{"host", uri.host}],
        connect_options: connect ++ [timeout: 5_000]
      ] ++ body ++ (Application.get_env(:bree, __MODULE__, [])[:req_options] || [])

    case Fetch.request(opts, @max_body, @timeout) do
      {:ok, %{status: status, body: raw}} ->
        audit(ctx, method, uri, status, args["secret"])

        cond do
          String.contains?(raw, secret_value) ->
            {:error, "failed", "the answer contained the secret; it was withheld"}

          status in 200..299 ->
            {:ok, %{"status" => status, "body" => Fetch.decode(raw)}}

          true ->
            {:error, "failed", "#{uri.host} answered #{method} with #{status}",
             %{"status" => status, "body" => Fetch.decode(raw)}}
        end

      {:error, :too_large} ->
        {:error, "failed", "#{uri.host}'s answer was larger than #{@max_body} bytes",
         %{"status" => 502}}

      {:error, e} ->
        {:error, "failed", "#{uri.host} couldn't be reached: #{Fetch.describe(e)}"}
    end
  end

  defp audit(ctx, method, uri, status, secret) do
    Bree.Audit.record!(ctx.org_id, "extension.http",
      principal_id: Bree.Extensions.Actions.attributed(ctx),
      subject: ctx.instance,
      outcome: if(status in 200..299, do: "ok", else: "error"),
      data: %{
        extension: ctx.extension.name,
        host: uri.host,
        method: method,
        path: uri.path,
        status: status,
        secret: secret
      }
    )
  end

  defp insecure_allowed?, do: Application.get_env(:bree, __MODULE__, [])[:allow_http] == true
  defp private_allowed?, do: Application.get_env(:bree, __MODULE__, [])[:allow_private] == true

  defp check(true, _, _), do: :ok
  defp check(_, code, m), do: {:error, code, m}
end
