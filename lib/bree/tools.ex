defmodule Bree.Tools do
  @moduledoc """
  The tools agents call through the core's MCP server. Tools are modules implementing
  `Bree.Tools.Tool`, registered in config (`:bree, Bree.Tools, tools: [...]`).
  """

  require Logger
  alias Bree.Audit
  alias Bree.Tools.Context

  @doc "Every registered tool module."
  def registry, do: :bree |> Application.get_env(__MODULE__, []) |> Keyword.get(:tools, [])

  @doc """
  The tools available to the calling agent: registered modules it's offered,
  then the provenance-scoped tools of the extension that started it, as maps.
  """
  def list(%Context{} = ctx),
    do:
      Enum.filter(registry(), &Bree.Tools.Tool.offered?(&1, ctx)) ++
        Bree.Extensions.Tools.for(ctx)

  @doc "A tool's name, description and input schema, module or map."
  def spec(%{name: n, description: d, input_schema: s}),
    do: %{name: n, description: d, input_schema: s}

  def spec(tool),
    do: %{name: tool.name(), description: tool.description(), input_schema: tool.input_schema()}

  @doc """
  Validates the arguments, calls the tool and audits the call. Returns `{:ok, text_or_map}`,
  `{:error, message}` when the tool or its arguments fail, or `{:error, :unknown_tool}`.
  """
  @spec call(Context.t(), String.t(), term) ::
          {:ok, String.t() | map} | {:error, String.t() | :unknown_tool}
  def call(%Context{} = ctx, name, args) do
    result =
      case Enum.find(list(ctx), &(spec(&1).name == name)) do
        nil ->
          {:error, :unknown_tool}

        tool ->
          with :ok <- validate(spec(tool).input_schema, args),
               :ok <- Bree.Tools.Policy.check(ctx, name, args),
               do: run(tool, ctx, args)
      end

    audit(ctx, name, result)
    result
  end

  defp run(%{call: fun} = tool, ctx, args) do
    case fun.(ctx, args) do
      {:ok, value} when is_binary(value) or is_map(value) -> {:ok, value}
      {:error, message} when is_binary(message) -> {:error, message}
    end
  rescue
    e ->
      Logger.error("tool #{tool.name} failed: " <> Exception.format(:error, e, __STACKTRACE__))
      {:error, "internal error"}
  end

  defp run(tool, ctx, args) do
    case tool.call(ctx, args) do
      {:ok, value} when is_binary(value) or is_map(value) -> {:ok, value}
      {:error, message} when is_binary(message) -> {:error, message}
    end
  rescue
    e ->
      Logger.error("tool #{tool.name()} failed: " <> Exception.format(:error, e, __STACKTRACE__))
      {:error, "internal error"}
  end

  defp audit(ctx, name, result) do
    {outcome, extra} =
      case result do
        {:ok, _} -> {"ok", %{}}
        {:error, :unknown_tool} -> {"error", %{error: "unknown tool"}}
        {:error, message} -> {"error", %{error: message}}
      end

    Audit.record!(ctx.org.id, "tool.call",
      agent_id: ctx.agent.id,
      principal_id: ctx.principal && ctx.principal.id,
      outcome: outcome,
      data: Map.merge(%{tool: name, outcome: outcome}, extra)
    )
  end

  @doc "Checks the top-level `required` keys and property `type`s of a JSON Schema object."
  def validate(schema, args) when is_map(args) do
    props = Map.get(schema, "properties", %{})
    missing = Enum.reject(Map.get(schema, "required", []), &Map.has_key?(args, &1))
    mistyped = for {k, v} <- args, wrong_type?(props[k], v), do: k

    cond do
      missing != [] ->
        {:error, "missing required arguments: " <> Enum.join(missing, ", ")}

      mistyped != [] ->
        {:error, "arguments of the wrong type: " <> Enum.join(Enum.sort(mistyped), ", ")}

      true ->
        :ok
    end
  end

  def validate(_schema, _args), do: {:error, "arguments must be an object"}

  defp wrong_type?(%{"type" => types}, value) when is_list(types),
    do: not Enum.any?(types, &type?(&1, value))

  defp wrong_type?(%{"type" => type}, value), do: not type?(type, value)
  defp wrong_type?(_, _), do: false

  defp type?("string", v), do: is_binary(v)
  defp type?("integer", v), do: is_integer(v)
  defp type?("number", v), do: is_number(v)
  defp type?("boolean", v), do: is_boolean(v)
  defp type?("object", v), do: is_map(v)
  defp type?("array", v), do: is_list(v)
  defp type?("null", v), do: is_nil(v)
  defp type?(_, _), do: false
end
