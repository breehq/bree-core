defmodule BreeWeb.MCP do
  @moduledoc """
  The core's MCP server: JSON-RPC over the Streamable HTTP transport, stateless, with JSON
  responses only. `handle/2` takes one decoded message and returns `{:reply, response}`
  for a request or `:accepted` for a notification or a response.
  """

  alias Bree.Tools
  alias Bree.Tools.Context

  @versions ["2025-06-18", "2025-03-26"]
  @latest hd(@versions)

  def supported_versions, do: @versions

  @spec handle(term, Context.t()) :: {:reply, map} | :accepted
  def handle(%{"jsonrpc" => "2.0", "method" => method, "id" => id} = msg, ctx)
      when is_binary(method) and (is_binary(id) or is_integer(id)) do
    reply =
      case request(method, Map.get(msg, "params") || %{}, ctx) do
        {:ok, result} -> %{jsonrpc: "2.0", id: id, result: result}
        {:error, code, message} -> error(id, code, message)
      end

    {:reply, reply}
  end

  def handle(%{"jsonrpc" => "2.0", "method" => method} = msg, _ctx)
      when is_binary(method) and not is_map_key(msg, "id"),
      do: :accepted

  def handle(%{"jsonrpc" => "2.0", "id" => _} = msg, _ctx)
      when is_map_key(msg, "result") or is_map_key(msg, "error"),
      do: :accepted

  def handle(_msg, _ctx), do: {:reply, error(nil, -32600, "Invalid Request")}

  def error(id, code, message),
    do: %{jsonrpc: "2.0", id: id, error: %{code: code, message: message}}

  defp request("initialize", params, _ctx) do
    version =
      if params["protocolVersion"] in @versions, do: params["protocolVersion"], else: @latest

    {:ok,
     %{
       protocolVersion: version,
       capabilities: %{tools: %{listChanged: false}},
       serverInfo: %{name: "bree", version: version()}
     }}
  end

  defp request("ping", _params, _ctx), do: {:ok, %{}}

  defp request("tools/list", _params, ctx) do
    tools =
      for tool <- Tools.list(ctx) do
        spec = Tools.spec(tool)
        %{name: spec.name, description: spec.description, inputSchema: spec.input_schema}
      end

    {:ok, %{tools: tools}}
  end

  defp request("tools/call", %{"name" => name} = params, ctx) when is_binary(name) do
    case Tools.call(ctx, name, Map.get(params, "arguments") || %{}) do
      {:ok, value} -> {:ok, content(value, false)}
      {:error, :unknown_tool} -> {:error, -32602, "Unknown tool: #{name}"}
      {:error, message} -> {:ok, content(message, true)}
    end
  end

  defp request("tools/call", _params, _ctx),
    do: {:error, -32602, "Invalid params: name is required"}

  defp request(method, _params, _ctx), do: {:error, -32601, "Method not found: #{method}"}

  defp content(value, error?) do
    text = if is_binary(value), do: value, else: Jason.encode!(value)
    %{content: [%{type: "text", text: text}], isError: error?}
  end

  defp version, do: :bree |> Application.spec(:vsn) |> to_string()
end
