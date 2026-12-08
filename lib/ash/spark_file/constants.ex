# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT
defmodule Ash.SparkFile.Constants do
  @moduledoc false

  alias Ash.SparkFile.{Literal, Parser, Parser.Node}
  require Literal

  def resolve(nodes, mode) do
    Enum.flat_map(nodes, fn
      %Node{name: "@", file: file, line: line, column: column} ->
        if mode == :strict do
          Parser.error!(
            file,
            {"@", {line, column}},
            "module attributes belong inside a declaration"
          )
        else
          []
        end

      %Node{children: children} = node when is_list(children) ->
        {children, _constants} = Enum.map_reduce(children, %{}, &resolve_child(&1, &2, mode))
        node = expand(%{node | children: nil}, %{}, node.file, mode)
        [%{node | children: Enum.reject(children, &is_nil/1)}]

      node ->
        [expand(node, %{}, node.file, mode)]
    end)
  end

  defp resolve_child(
         %Node{name: "@", arguments: [name, value], file: file, line: line, column: column} = node,
         constants,
         mode
       ) do
    value = expand(value, constants, file, mode)

    if mode == :strict and not static?(value) do
      Parser.error!(
        file,
        {"@" <> name, {line, column}},
        "module attribute @#{name} requires a static value"
      )
    end

    cursor_node =
      if mode == :editor && (cursor(value) || Parser.binding_completion(value)),
        do: %{node | arguments: [name, value]}

    {cursor_node, Map.put(constants, name, value)}
  end

  defp resolve_child(node, constants, mode),
    do: {expand(node, constants, node.file, mode), constants}

  defp expand({:constant_reference, "__ash_spark_completion__", _, _}, constants, _file, :editor),
    do: {:constant_cursor, Map.keys(constants)}

  defp expand({:constant_reference, name, position, kind} = reference, constants, file, mode) do
    case Map.fetch(constants, name) do
      {:ok, value} when kind == :expression -> {:constant_expression, value}
      {:ok, value} -> value
      :error when mode == :editor -> reference
      :error -> Parser.error!(file, position, "undefined module attribute @#{name}")
    end
  end

  defp expand(%Node{name: "@", line: line, column: column}, _constants, file, :strict),
    do:
      Parser.error!(
        file,
        {"@", {line, column}},
        "module attributes belong directly inside a declaration"
      )

  defp expand(%Node{} = node, constants, file, mode) do
    arguments = expand(node.arguments, constants, file, mode)
    node = Parser.locate_constraint_constants(node, arguments)

    locations =
      Enum.map(node.constraint_locations, fn {key, path, line, column, end_column} ->
        key =
          case key do
            {:constant_reference, _, _, _} ->
              key |> expand(constants, file, mode) |> Parser.constraint_map_key()

            _ ->
              key
          end

        {key, expand(path, constants, file, mode), line, column, end_column}
      end)

    %{
      node
      | arguments: arguments,
        children: expand(node.children, constants, file, mode),
        constraint_locations: locations
    }
  end

  defp expand({:literal, _} = literal, _constants, _file, _mode), do: literal

  defp expand(values, constants, file, mode) when is_list(values),
    do: Enum.map(values, &expand(&1, constants, file, mode))

  defp expand(tuple, constants, file, mode) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> expand(constants, file, mode) |> List.to_tuple()

  defp expand(value, _constants, _file, _mode), do: value

  def cursor({:constant_cursor, names}), do: {:constant, names}

  def cursor(%Node{arguments: arguments, children: children}),
    do: cursor(arguments) || cursor(children)

  def cursor(values) when is_list(values), do: Enum.find_value(values, &cursor/1)
  def cursor(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> cursor()
  def cursor(_), do: nil

  defp static?({kind, _}) when kind in [:literal, :string, :symbol, :bitstring, :reference],
    do: true

  defp static?({:regex_sigil, _, _, _}), do: true
  defp static?({:struct, _, fields}), do: static?(fields)

  defp static?({kind, values}) when kind in [:list, :tuple, :map, :integer_range],
    do: static?(values)

  defp static?({:option, _key, value}), do: static?(value)

  defp static?({kind, key, value}) when kind in [:map_entry, :entry],
    do: static?(key) and static?(value)

  defp static?({:call, "implementation", [_]}), do: true
  defp static?({:call, name, args}) when Literal.is_constructor(name), do: static?(args)
  defp static?(values) when is_list(values), do: Enum.all?(values, &static?/1)
  defp static?(value), do: is_binary(value)
end
