defmodule Bree.Tools do
  @moduledoc """
  The tools agents call through the core's MCP server. Tools are modules implementing
  `Bree.Tools.Tool`, registered in config (`:bree, Bree.Tools, tools: [...]`).
  """

  require Logger
  alias Bree.{Audit, Profiles}
  alias Bree.Tools.Context

  @in_apps ~w(bree_help whoami)
  @delegation_sections [:tasks, :repositories, :environments, :extensions]

  @doc "Every registered tool module."
  def registry, do: :bree |> Application.get_env(__MODULE__, []) |> Keyword.get(:tools, [])

  @doc """
  The tools offered to the calling agent: registered modules it's offered, the
  provenance-scoped tools of the extension that started it, then the tools of
  the organization's MCP servers for its kind, as maps. An agent in a connected
  app's conversation gets only `bree_help`, `whoami` and the app's listed tools
  (ADR 0039). The agent's profile then narrows that, and a trial's agent gets
  only the tools the trial names, never delegation (ADR 0040).
  """
  def offered(%Context{} = ctx),
    do: ctx |> unnarrowed() |> narrow(Profiles.of(ctx.agent)) |> tried(ctx.agent.trial_tools)

  defp tried(tools, nil), do: tools

  defp tried(tools, patterns) do
    named = %{tools: patterns}
    Enum.filter(tools, &(not delegation?(&1) and Profiles.names?(named, spec(&1).name)))
  end

  defp narrow(tools, nil), do: tools
  defp narrow(tools, version), do: Enum.filter(tools, &in_profile?(&1, version))

  defp in_profile?(tool, version) do
    name = spec(tool).name

    name == "bree_help" or
      ((Profiles.delegates?(version) or not delegation?(tool)) and Profiles.names?(version, name))
  end

  defp delegation?(tool),
    do: is_atom(tool) and tool.catalog().section in @delegation_sections

  defp unnarrowed(%Context{agent: %{app_id: nil}} = ctx) do
    Enum.filter(registry(), &Bree.Tools.Tool.offered?(&1, ctx)) ++
      Bree.Extensions.Tools.for(ctx) ++ Bree.MCP.Servers.tools_for(ctx)
  end

  defp unnarrowed(%Context{} = ctx) do
    Enum.filter(registry(), &(&1.name() in @in_apps and Bree.Tools.Tool.offered?(&1, ctx))) ++
      Bree.MCP.Servers.app_tools(ctx)
  end

  @doc "The offered tools the policy lets the agent list (see `Bree.Tools.Policy.listable/2`)."
  def list(%Context{} = ctx) do
    tools = offered(ctx)
    allowed = Bree.Tools.Policy.listable(ctx, Enum.map(tools, &spec(&1).name))
    Enum.filter(tools, &MapSet.member?(allowed, spec(&1).name))
  end

  @doc "A tool's description, in its plain form for an agent that doesn't delegate."
  def description(tool, false) when is_atom(tool) do
    if function_exported?(tool, :plain_description, 0),
      do: tool.plain_description(),
      else: tool.description()
  end

  def description(tool, _delegates?), do: spec(tool).description

  @doc "A tool's name, description and input schema, module or map."
  def spec(%{name: n, description: d, input_schema: s}),
    do: %{name: n, description: d, input_schema: s}

  def spec(tool),
    do: %{name: tool.name(), description: tool.description(), input_schema: tool.input_schema()}

  @doc """
  Validates the arguments, decides the call by the organization's policy
  (asking a person first when a rule says to), calls the tool and audits the
  call. In a connected app's conversation the audit event and the log keep the
  arguments' size, never them or an error's text (ADR 0039). Returns `{:ok, value}` (text, a map, or a `Bree.MCP.Result` from a
  proxied server), `{:error, message}` when the tool, its arguments or the
  policy refuse, or `{:error, :unknown_tool}`.
  """
  @spec call(Context.t(), String.t(), term) ::
          {:ok, String.t() | map} | {:error, String.t() | :unknown_tool}
  def call(%Context{} = ctx, name, args) do
    started = System.monotonic_time(:millisecond)

    {result, info} =
      case Enum.find(offered(ctx), &(spec(&1).name == name)) do
        nil ->
          missing(ctx, name)

        tool ->
          with :ok <- validate(spec(tool).input_schema, args),
               {:ok, info} <- decide(ctx, tool, args) do
            execute(tool, ctx, args, info)
          else
            {:refused, message, info} -> {{:error, message}, info}
            {:error, message} -> {{:error, message}, %{}}
          end
      end

    audit(ctx, name, args, result, Map.put(info, :duration_ms, elapsed(started)))
    result
  end

  defp missing(ctx, name) do
    if Enum.any?(unnarrowed(ctx), &(spec(&1).name == name)) do
      message = "your profile doesn't offer #{name}"
      {{:error, message}, %{policy: "deny"}}
    else
      {{:error, :unknown_tool}, %{}}
    end
  end

  defp elapsed(started), do: System.monotonic_time(:millisecond) - started

  defp decide(ctx, tool, args) do
    name = spec(tool).name

    case Bree.Tools.Policy.check(ctx, name, args) do
      :ok ->
        {:ok, %{policy: "allow"}}

      {:error, message} ->
        {:refused, message, %{policy: "deny"}}

      {:ask, decision} ->
        case Bree.Tools.Approvals.ask(ctx, spec(tool), args, decision) do
          {:ok, approval, :grant} ->
            {:ok, %{policy: "ask", approval_id: approval.id}}

          {:ok, approval, how} ->
            {:ok, asked(approval, how) |> Map.put(:once, approval)}

          {:error, message, approval, how} ->
            {:refused, message, asked(approval, how)}
        end
    end
  end

  defp asked(approval, :joined), do: %{policy: "ask", approval_id: approval.id, joined: true}
  defp asked(approval, _how), do: %{policy: "ask", approval_id: approval.id}

  # An asked call runs once for its approval; a retry that joined it gets that run's result.
  defp execute(tool, ctx, args, %{once: approval} = info) do
    {result, ran?} = Bree.Tools.Approvals.run_once(approval, fn -> run(tool, ctx, args) end)
    info = info |> Map.delete(:once) |> Map.put(:ran, true)
    {result, if(ran?, do: info, else: Map.put(info, :reused, true))}
  end

  defp execute(tool, ctx, args, info), do: {run(tool, ctx, args), Map.put(info, :ran, true)}

  defp run(%{call: fun} = tool, ctx, args) do
    case fun.(ctx, args) do
      {:ok, value} when is_binary(value) or is_map(value) -> {:ok, value}
      {:error, message} when is_binary(message) -> {:error, message}
    end
  rescue
    e ->
      Logger.error("tool #{tool.name} failed: " <> failure(ctx, e, __STACKTRACE__))
      {:error, "internal error"}
  end

  defp run(tool, ctx, args) do
    case tool.call(ctx, args) do
      {:ok, value} when is_binary(value) or is_map(value) -> {:ok, value}
      {:error, message} when is_binary(message) -> {:error, message}
    end
  rescue
    e ->
      Logger.error("tool #{tool.name()} failed: " <> failure(ctx, e, __STACKTRACE__))
      {:error, "internal error"}
  end

  defp failure(%Context{agent: %{app_id: nil}}, e, stack), do: Exception.format(:error, e, stack)
  defp failure(_ctx, e, _stack), do: inspect(e.__struct__)

  @max_audited_args 4_096

  defp audit(ctx, name, args, result, info) do
    {outcome, extra} =
      case result do
        {:ok, %Bree.MCP.Result{error?: true, bytes: bytes}} ->
          {"error", %{error: "the server reported an error", result_bytes: bytes}}

        {:ok, %Bree.MCP.Result{bytes: bytes}} ->
          {"ok", %{result_bytes: bytes}}

        {:ok, value} ->
          {"ok", %{result_bytes: byte_size(text(value))}}

        {:error, :unknown_tool} ->
          {"error", %{error: "unknown tool"}}

        {:error, message} ->
          {if(info[:policy] in ["deny", "ask"] and not Map.has_key?(info, :ran),
             do: "denied",
             else: "error"
           ), %{error: message}}
      end

    Audit.record!(ctx.org.id, "tool.call",
      agent_id: ctx.agent.id,
      principal_id: ctx.principal && ctx.principal.id,
      outcome: outcome,
      data:
        %{tool: name, outcome: outcome}
        |> Map.merge(extra)
        |> Map.merge(Map.take(info, [:policy, :approval_id, :duration_ms, :joined, :reused]))
        |> Map.merge(server(name))
        |> recorded(ctx, args)
    )
  end

  defp recorded(data, %Context{agent: %{app_id: nil}}, args),
    do: Map.put(data, :arguments, audited_args(args))

  defp recorded(data, _ctx, args),
    do: data |> Map.delete(:error) |> Map.put(:argument_bytes, byte_size(Jason.encode!(args)))

  defp text(value) when is_binary(value), do: value
  defp text(value), do: Jason.encode!(value)

  defp server(name) do
    case String.split(name, "__", parts: 2) do
      [server, _] -> %{server: server}
      _ -> %{}
    end
  end

  defp audited_args(args) do
    json = Jason.encode!(args)

    if byte_size(json) > @max_audited_args,
      do: %{"truncated" => String.slice(json, 0, @max_audited_args)},
      else: args
  rescue
    _ -> %{"unencodable" => true}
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
