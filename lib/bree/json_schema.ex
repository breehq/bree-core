defmodule Bree.JSONSchema do
  @moduledoc """
  The subset of JSON Schema Bree checks answers and tool arguments against:
  `type` (one or a list), `properties`, `required`, `additionalProperties`
  (false or a schema), `items`, `enum`, `const`, `minimum`, `maximum`,
  `minLength`, `maxLength`, `minItems`, `maxItems`. Other keywords are
  ignored. Errors name the path.
  """

  @spec validate(map, term) :: :ok | {:error, String.t()}
  def validate(schema, value), do: check(schema, value, "$")

  @spec valid_schema?(term) :: boolean
  def valid_schema?(%{} = schema),
    do: is_map(schema) and byte_size(Jason.encode!(schema)) <= 50_000

  def valid_schema?(_), do: false

  defp check(schema, value, path) when is_map(schema) do
    with :ok <- type(schema["type"], value, path),
         :ok <- enum(schema, value, path),
         :ok <- bounds(schema, value, path),
         :ok <- object(schema, value, path),
         do: array(schema, value, path)
  end

  defp check(_schema, _value, _path), do: :ok

  defp type(nil, _, _), do: :ok

  defp type(types, value, path) when is_list(types) do
    if Enum.any?(types, &type?(&1, value)),
      do: :ok,
      else: {:error, "#{path} must be #{Enum.join(types, " or ")}"}
  end

  defp type(t, value, path),
    do: if(type?(t, value), do: :ok, else: {:error, "#{path} must be #{article(t)}"})

  defp article(t) when t in ["object", "array", "integer"], do: "an #{t}"
  defp article(t), do: "a #{t}"

  defp type?("string", v), do: is_binary(v)
  defp type?("integer", v), do: is_integer(v)
  defp type?("number", v), do: is_number(v)
  defp type?("boolean", v), do: is_boolean(v)
  defp type?("object", v), do: is_map(v)
  defp type?("array", v), do: is_list(v)
  defp type?("null", v), do: is_nil(v)
  defp type?(_, _), do: true

  defp enum(%{"enum" => options}, value, path) when is_list(options),
    do:
      if(value in options,
        do: :ok,
        else: {:error, "#{path} must be one of #{Enum.map_join(options, ", ", &Jason.encode!/1)}"}
      )

  defp enum(%{"const" => c}, value, path),
    do: if(value == c, do: :ok, else: {:error, "#{path} must be #{Jason.encode!(c)}"})

  defp enum(_, _, _), do: :ok

  defp bounds(schema, value, path) when is_number(value) do
    cond do
      is_number(schema["minimum"]) and value < schema["minimum"] ->
        {:error, "#{path} must be at least #{schema["minimum"]}"}

      is_number(schema["maximum"]) and value > schema["maximum"] ->
        {:error, "#{path} must be at most #{schema["maximum"]}"}

      true ->
        :ok
    end
  end

  defp bounds(schema, value, path) when is_binary(value) do
    len = String.length(value)

    cond do
      is_integer(schema["minLength"]) and len < schema["minLength"] ->
        {:error, "#{path} is shorter than #{schema["minLength"]}"}

      is_integer(schema["maxLength"]) and len > schema["maxLength"] ->
        {:error, "#{path} is longer than #{schema["maxLength"]}"}

      true ->
        :ok
    end
  end

  defp bounds(schema, value, path) when is_list(value) do
    n = length(value)

    cond do
      is_integer(schema["minItems"]) and n < schema["minItems"] ->
        {:error, "#{path} has fewer than #{schema["minItems"]} items"}

      is_integer(schema["maxItems"]) and n > schema["maxItems"] ->
        {:error, "#{path} has more than #{schema["maxItems"]} items"}

      true ->
        :ok
    end
  end

  defp bounds(_, _, _), do: :ok

  defp object(schema, value, path) when is_map(value) do
    props = schema["properties"] || %{}
    missing = Enum.reject(schema["required"] || [], &Map.has_key?(value, &1))

    if missing != [] do
      {:error, "#{path} is missing #{Enum.join(missing, ", ")}"}
    else
      Enum.reduce_while(value, :ok, fn {k, v}, :ok ->
        sub =
          cond do
            Map.has_key?(props, k) -> {:schema, props[k]}
            schema["additionalProperties"] == false -> :refused
            is_map(schema["additionalProperties"]) -> {:schema, schema["additionalProperties"]}
            true -> :any
          end

        case sub do
          :refused ->
            {:halt, {:error, "#{path} has an unexpected property #{k}"}}

          :any ->
            {:cont, :ok}

          {:schema, s} ->
            case check(s, v, "#{path}.#{k}") do
              :ok -> {:cont, :ok}
              e -> {:halt, e}
            end
        end
      end)
    end
  end

  defp object(_, _, _), do: :ok

  defp array(%{"items" => items}, value, path) when is_list(value) and is_map(items) do
    value
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {v, i}, :ok ->
      case check(items, v, "#{path}[#{i}]") do
        :ok -> {:cont, :ok}
        e -> {:halt, e}
      end
    end)
  end

  defp array(_, _, _), do: :ok
end
