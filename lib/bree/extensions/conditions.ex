defmodule Bree.Extensions.Conditions do
  @moduledoc """
  Subscription conditions and key templates over an event (protocol,
  *Conditions* and *Keys*). A path is dotted into the payload, or into the
  envelope when it starts with `$`. `[]` in a path means any element. A
  condition is a value (equal), or one of `in`, `prefix`, `exists`,
  `contains` and `not`. Nothing else exists: finer filtering is the
  handler's job.
  """

  @operators ~w(in prefix exists contains not)
  @max_keys 100

  @doc "Validates conditions from a manifest. Returns `:ok` or `{:error, message}`."
  @spec validate(term) :: :ok | {:error, String.t()}
  def validate(where) when is_map(where) do
    Enum.reduce_while(where, :ok, fn {path, cond}, :ok ->
      with :ok <- validate_path(path), :ok <- validate_condition(path, cond) do
        {:cont, :ok}
      else
        error -> {:halt, error}
      end
    end)
  end

  def validate(_), do: {:error, "conditions are an object of path to condition"}

  defp validate_condition(path, %{} = cond) when map_size(cond) == 1 do
    case Enum.at(cond, 0) do
      {"in", values} when is_list(values) and values != [] ->
        if Enum.all?(values, &scalar?/1), do: :ok, else: bad(path, "in takes scalars")

      {"prefix", prefix} when is_binary(prefix) ->
        :ok

      {"exists", flag} when is_boolean(flag) ->
        :ok

      {"contains", value} ->
        if scalar?(value), do: :ok, else: bad(path, "contains takes a scalar")

      {"not", inner} ->
        validate_condition(path, inner)

      {op, _} when op in @operators ->
        bad(path, "#{op} has the wrong kind of value")

      {op, _} ->
        bad(path, "#{op} isn't a condition; use one of #{Enum.join(@operators, ", ")}")
    end
  end

  defp validate_condition(path, %{}), do: bad(path, "a condition object has exactly one operator")

  defp validate_condition(path, value),
    do: if(scalar?(value), do: :ok, else: bad(path, "equality takes a scalar"))

  defp bad(path, message), do: {:error, "condition on #{path}: #{message}"}

  defp scalar?(v), do: is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v)

  @doc "Validates a path."
  def validate_path("$" <> path) when byte_size(path) in 1..299, do: validate_path(path)

  def validate_path(path) when is_binary(path) and byte_size(path) in 1..300 do
    segments = segments(path)

    if Enum.all?(segments, &(&1 == :each or Regex.match?(~r/^[A-Za-z0-9_\-]+$/, &1))) and
         hd(segments) != :each,
       do: :ok,
       else: {:error, "#{inspect(path)} isn't a path"}
  end

  def validate_path(path), do: {:error, "#{inspect(path)} isn't a path"}

  @doc """
  Whether the event, as its protocol map (string keys), meets every condition.
  `self` is the extension's name, for `$self`.
  """
  @spec met?(map, map, String.t() | nil) :: boolean
  def met?(where, event, self \\ nil)
  def met?(where, _event, _self) when map_size(where) == 0, do: true

  def met?(where, event, self) do
    Enum.all?(where, fn {path, cond} -> holds?(values(event, path), cond, self) end)
  end

  defp holds?(values, %{"not" => inner}, self), do: not holds?(values, inner, self)
  defp holds?(values, %{"exists" => true}, _), do: Enum.any?(values, &(not is_nil(&1)))
  defp holds?(values, %{"exists" => false}, _), do: Enum.all?(values, &is_nil/1)

  defp holds?(values, %{"in" => options}, self),
    do: Enum.any?(values, fn v -> Enum.any?(options, &(v == resolve(&1, self))) end)

  defp holds?(values, %{"prefix" => prefix}, _),
    do: Enum.any?(values, &(is_binary(&1) and String.starts_with?(&1, prefix)))

  defp holds?(values, %{"contains" => x}, self) do
    x = resolve(x, self)

    Enum.any?(values, fn
      list when is_list(list) -> x in list
      v -> v == x
    end)
  end

  defp holds?(values, value, self), do: Enum.any?(values, &(&1 == resolve(value, self)))

  defp resolve("$self", self), do: self
  defp resolve(value, _), do: value

  @doc """
  Every value at `path` in the event: one, or one per element where the path
  goes through `[]`. A missing value is `nil`.
  """
  @spec values(map, String.t()) :: [term]
  def values(event, "$" <> path), do: walk([event], segments(path))
  def values(event, path), do: walk([event["payload"]], segments(path))

  defp walk(values, []), do: values

  defp walk(values, [:each | rest]) do
    values
    |> Enum.flat_map(fn
      list when is_list(list) -> list
      _ -> []
    end)
    |> walk(rest)
  end

  defp walk(values, [key | rest]) do
    values
    |> Enum.map(fn
      %{} = map -> Map.get(map, key)
      _ -> nil
    end)
    |> walk(rest)
  end

  defp segments(path) do
    path
    |> String.split(".")
    |> Enum.flat_map(fn segment ->
      case String.split(segment, "[]") do
        [name] -> [name]
        [name, ""] when name != "" -> [name, :each]
        _ -> [segment]
      end
    end)
  end

  @doc "Validates a key template: text with at least one `{path}`."
  @spec validate_key(term) :: :ok | {:error, String.t()}
  def validate_key(template) when is_binary(template) and byte_size(template) in 1..500 do
    paths = Regex.scan(~r/\{([^{}]+)\}/, template, capture: :all_but_first) |> List.flatten()

    cond do
      paths == [] ->
        {:error, "key #{inspect(template)} has no {path}"}

      true ->
        Enum.find_value(
          paths,
          :ok,
          &(match?({:error, _}, validate_path(&1)) && validate_path(&1))
        )
    end
  end

  def validate_key(template), do: {:error, "key #{inspect(template)} isn't a template"}

  @doc """
  The keys a template yields for an event: one, one per element of a path
  through `[]`, or none when a value is missing or isn't a string or number.
  """
  @spec keys(String.t(), map) :: [String.t()]
  def keys(template, event) do
    parts = Regex.split(~r/\{[^{}]+\}/, template, include_captures: true)

    parts
    |> Enum.reduce([""], fn part, acc ->
      case Regex.run(~r/^\{([^{}]+)\}$/, part) do
        [_, path] ->
          values =
            event
            |> values(path)
            |> Enum.filter(&keyable?/1)
            |> Enum.uniq()
            |> Enum.take(@max_keys)

          for(prefix <- acc, v <- values, do: prefix <> to_string(v)) |> Enum.take(@max_keys)

        nil ->
          Enum.map(acc, &(&1 <> part))
      end
    end)
    |> Enum.uniq()
    |> Enum.filter(&(byte_size(&1) <= 1000))
    |> Enum.take(@max_keys)
  end

  @doc "At most this many keys come from one template and one event."
  def max_keys, do: @max_keys

  defp keyable?(v), do: (is_binary(v) and v != "") or is_integer(v)
end
