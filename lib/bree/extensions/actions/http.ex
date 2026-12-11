defmodule Bree.Extensions.Actions.HTTP do
  @moduledoc """
  `http.request`: another system's API, with an organization secret the
  extension was granted for named hosts, added by the core. HTTPS only, no
  redirects, no private addresses, bounded bodies. The secret never reaches
  the worker; an answer that echoes it has it removed.
  """

  alias Bree.Secrets

  @methods ~w(GET POST PUT PATCH DELETE)
  @max_body 1_000_000

  def request(ctx, args) do
    method = String.upcase(args["method"] || "GET")

    with :ok <-
           check(method in @methods, "invalid", "method is one of #{Enum.join(@methods, ", ")}"),
         {:ok, uri} <- url(args["url"]),
         {:ok, injected, secret_value} <- secret(ctx, args["secret"], uri),
         {:ok, target} <- target(uri),
         {:ok, headers} <- headers(args["headers"]) do
      send_request(ctx, method, target, headers ++ injected, args, secret_value)
    end
  end

  # Where the request goes: the URL's host, which must be public, unless the
  # operator maps the host to another address (tests reach their fakes so).
  defp target(%URI{host: host} = uri) do
    case (Application.get_env(:bree, __MODULE__, [])[:upstreams] || %{})[host] do
      nil ->
        with :ok <- public_address(uri), do: {:ok, uri}

      base ->
        upstream = URI.parse(base)
        {:ok, %{uri | scheme: upstream.scheme, host: upstream.host, port: upstream.port}}
    end
  end

  defp url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "https", host: h} = uri when is_binary(h) and h != "" ->
        {:ok, uri}

      %URI{scheme: "http", host: h} = uri when is_binary(h) and h != "" ->
        if insecure_allowed?(), do: {:ok, uri}, else: {:error, "denied", "only https URLs"}

      _ ->
        {:error, "invalid", "url must be an https URL"}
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
          {:ok, value, secret} -> {:ok, injection(secret.grant, host, value), value}
          {:error, :not_found} -> {:error, "not_found", "the organization has no secret #{name}"}
          {:error, _} -> {:error, "failed", "secret #{name} couldn't be read"}
        end
    end
  end

  # As the secret's grant sends it to this host at egress, else as a bearer token.
  defp injection(grant, host, value) do
    rule =
      grant
      |> Kernel.||(%{})
      |> Map.get("egress", [])
      |> List.wrap()
      |> Enum.find(fn r -> host in List.wrap(r["hosts"]) end)

    case rule do
      %{"username" => user} ->
        [{"authorization", "Basic " <> Base.encode64(user <> ":" <> value)}]

      %{"header" => h} = r ->
        [{String.downcase(h), (r["prefix"] || "") <> value}]

      _ ->
        [{"authorization", "Bearer " <> value}]
    end
  end

  defp public_address(%URI{host: host}) do
    if private_allowed?() do
      :ok
    else
      case :inet.getaddrs(String.to_charlist(host), :inet) do
        {:ok, addrs} ->
          if Enum.any?(addrs, &private?/1),
            do: {:error, "denied", "#{host} resolves to a private address"},
            else: :ok

        {:error, _} ->
          {:error, "failed", "#{host} doesn't resolve"}
      end
    end
  end

  defp private?({10, _, _, _}), do: true
  defp private?({127, _, _, _}), do: true
  defp private?({169, 254, _, _}), do: true
  defp private?({172, b, _, _}) when b in 16..31, do: true
  defp private?({192, 168, _, _}), do: true
  defp private?({100, b, _, _}) when b in 64..127, do: true
  defp private?({0, _, _, _}), do: true
  defp private?(_), do: false

  @refused_headers ~w(authorization host content-length cookie proxy-authorization transfer-encoding connection)

  defp headers(nil), do: {:ok, []}

  defp headers(%{} = h) do
    list = for {k, v} <- h, is_binary(v), do: {String.downcase(k), v}

    case Enum.find(list, fn {k, _} -> k in @refused_headers end) do
      nil -> {:ok, list}
      {k, _} -> {:error, "denied", "the #{k} header is set by the core"}
    end
  end

  defp headers(_), do: {:error, "invalid", "headers is an object"}

  defp send_request(ctx, method, uri, headers, args, secret_value) do
    body =
      case args["body"] do
        nil -> []
        b when is_map(b) or is_list(b) -> [json: b]
        b when is_binary(b) -> [body: b]
      end

    req =
      Req.new(
        [
          method: method |> String.downcase() |> String.to_existing_atom(),
          url: URI.to_string(uri),
          headers: headers,
          retry: false,
          redirect: false,
          receive_timeout: 20_000,
          max_retries: 0
        ] ++ body ++ (Application.get_env(:bree, __MODULE__, [])[:req_options] || [])
      )

    case Req.request(req) do
      {:ok, %{status: status, body: resp_body}} ->
        encoded = if is_binary(resp_body), do: resp_body, else: Jason.encode!(resp_body)

        cond do
          byte_size(encoded) > @max_body ->
            {:error, "failed", "the answer was larger than #{@max_body} bytes"}

          String.contains?(encoded, secret_value) ->
            {:error, "failed", "the answer contained the secret; it was withheld"}

          true ->
            if method != "GET" do
              Bree.Audit.record!(ctx.org_id, "extension.http",
                principal_id: Bree.Extensions.Actions.attributed(ctx),
                subject: ctx.actor,
                outcome: if(status in 200..299, do: "ok", else: "error"),
                data: %{
                  extension: ctx.extension.name,
                  host: uri.host,
                  method: method,
                  path: uri.path,
                  status: status,
                  secret: args["secret"]
                }
              )
            end

            if status in 200..299,
              do: {:ok, %{"status" => status, "body" => resp_body}},
              else:
                {:error, "failed", "#{uri.host} answered #{method} with #{status}",
                 %{"status" => status, "body" => resp_body}}
        end

      {:error, e} ->
        {:error, "failed", "#{uri.host} couldn't be reached: #{Exception.message(e)}"}
    end
  end

  defp insecure_allowed?, do: Application.get_env(:bree, __MODULE__, [])[:allow_http] == true
  defp private_allowed?, do: Application.get_env(:bree, __MODULE__, [])[:allow_private] == true

  defp check(true, _, _), do: :ok
  defp check(_, code, m), do: {:error, code, m}
end
