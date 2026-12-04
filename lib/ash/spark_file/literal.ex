# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Literal do
  @moduledoc false

  import Ash.SparkFile, only: [error!: 2, module!: 2]

  @formats %{
    "date" => {Date, :from_iso8601},
    "time" => {Time, :from_iso8601},
    "naive_datetime" => {NaiveDateTime, :from_iso8601},
    "utc_datetime" => {DateTime, :from_iso8601}
  }
  @constructors Map.keys(@formats) ++ ["decimal", "ci_string", "duration", "regex", "bytes"]

  defguard is_constructor(name) when name in @constructors

  def emit!(name, arguments, node) do
    case parse_literal(name, arguments) do
      {:ok, value} -> Macro.escape(value)
      {:runtime_ast, ast} -> ast
      {:error, reason} -> error!(node, "invalid #{name} literal: #{reason}")
    end
  end

  def struct!(name, {:%{}, _, _} = fields, node),
    do: {:%, [], [module!(node, name), fields]}

  def struct!(_, _, node), do: error!(node, "expected struct(ModuleName, %{fields})")

  defp parse_literal(name, [{:literal, value}])
       when is_map_key(@formats, name) and is_binary(value) do
    {module, function} = Map.fetch!(@formats, name)

    case apply(module, function, [value]) do
      {:ok, literal} -> {:ok, literal}
      {:ok, datetime, _offset} -> {:ok, datetime}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  defp parse_literal("decimal", [{:literal, value}]) when is_binary(value) do
    case Decimal.parse(value) do
      {decimal, ""} -> {:ok, decimal}
      _ -> {:error, "expected a decimal number in a string"}
    end
  end

  defp parse_literal("decimal", [{:literal, value}]) when is_integer(value),
    do: {:ok, Decimal.new(value)}

  defp parse_literal("bytes", arguments) do
    if Enum.all?(
         arguments,
         &match?({:literal, byte} when is_integer(byte) and byte in 0..255, &1)
       ) do
      {:ok, :erlang.list_to_binary(Enum.map(arguments, &elem(&1, 1)))}
    else
      {:error, "expected integer bytes from 0 to 255"}
    end
  end

  defp parse_literal("ci_string", [{:literal, value}]) when is_binary(value),
    do: {:ok, Ash.CiString.new(value)}

  defp parse_literal("duration", arguments) do
    case duration_parts(arguments) do
      {:ok, parts} ->
        {:ok, Duration.new!(parts)}

      :error ->
        {:error, "expected named integer parts and optional microsecond: (value, precision)"}
    end
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  defp parse_literal("regex", [{:literal, pattern}]) when is_binary(pattern),
    do: compile_regex(pattern, "")

  defp parse_literal("regex", [{:literal, pattern}, {:literal, flags}])
       when is_binary(pattern) and is_binary(flags),
       do: compile_regex(pattern, flags)

  defp parse_literal("regex", _), do: {:error, "expected a pattern and optional flags as strings"}
  defp parse_literal(_name, _), do: {:error, "expected one literal value"}

  @duration_units %{
    "year" => :year,
    "month" => :month,
    "week" => :week,
    "day" => :day,
    "hour" => :hour,
    "minute" => :minute,
    "second" => :second
  }

  defp duration_parts(arguments) do
    result =
      Enum.reduce_while(arguments, [], fn
        {:option, name, {:literal, value}}, parts
        when is_map_key(@duration_units, name) and is_integer(value) ->
          {:cont, [{Map.fetch!(@duration_units, name), value} | parts]}

        {:option, "microsecond", {:tuple, [{:literal, value}, {:literal, precision}]}}, parts
        when is_integer(value) and is_integer(precision) ->
          {:cont, [{:microsecond, {value, precision}} | parts]}

        _, _ ->
          {:halt, :error}
      end)

    case result do
      :error -> :error
      parts -> {:ok, Enum.reverse(parts)}
    end
  end

  defp compile_regex(pattern, flags) do
    case Regex.compile(pattern, flags) do
      {:ok, _} -> {:runtime_ast, {{:., [], [Regex, :compile!]}, [], [pattern, flags]}}
      {:error, error} -> {:error, inspect(error)}
    end
  end
end
