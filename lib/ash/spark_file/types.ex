# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Types do
  @moduledoc false

  alias Ash.SparkFile.{Aliases, Parser}

  def module({:tuple, [array, type]}) when array in ["array", {:symbol, "array"}] do
    if module = module(type), do: {:array, module}
  end

  def module({:symbol, name}), do: module(name)

  def module(name) when is_binary(name) do
    module =
      Enum.find_value(Ash.Type.Registry.short_names(), fn {key, module} ->
        if Atom.to_string(key) == name, do: module
      end) || Aliases.compiled_module(name)

    if module && Ash.Type.ash_type?(module), do: module
  end

  def module(name) when is_atom(name) and not is_nil(name) do
    type = Ash.Type.get_type(name)
    if Ash.Type.ash_type?(type), do: type
  end

  def module(_value), do: nil

  def catalog(declarations) do
    for %{name: kind, arguments: [name | _]} = node <- declarations,
        kind in ["enum", "new_type", "typed_struct"],
        Parser.module_name?(name),
        into: %{} do
      type =
        case kind do
          "new_type" -> {:new_type, declaration_type(node, :new_type)}
          "typed_struct" -> {:new_type, :struct}
          "enum" -> {:source_enum}
        end

      {canonical_name(name), type}
    end
  end

  def resolve(reference, catalog), do: resolve(reference, catalog, MapSet.new())

  defp resolve({:tuple, [array, item]}, catalog, seen)
       when array in ["array", {:symbol, "array"}],
       do: resolve({:array, item}, catalog, seen)

  defp resolve({:array, item}, catalog, seen) do
    if item = resolve(item, catalog, seen), do: {:array, item}
  end

  defp resolve({:symbol, name}, catalog, seen), do: resolve(name, catalog, seen)

  defp resolve(reference, catalog, seen) do
    name = canonical_name(reference)

    if MapSet.member?(seen, name) do
      nil
    else
      case Map.fetch(catalog, name) do
        {:ok, {:new_type, subtype}} ->
          {:new_type, resolve(subtype, catalog, MapSet.put(seen, name))}

        {:ok, {:source_enum}} ->
          {:source_enum}

        :error ->
          module(reference)
      end
    end
  end

  defp canonical_name(name) when is_atom(name), do: name |> Atom.to_string() |> canonical_name()
  defp canonical_name("Elixir." <> name), do: name
  defp canonical_name(name), do: name

  def declaration_type(node, :new_type), do: declaration_option(node, "subtype_of")

  def declaration_type(node, entity) do
    type_key =
      if entity.target in [Ash.Resource.Actions.Action, Ash.Notifier.PubSub.Publication],
        do: :returns,
        else: :type

    names = Spark.Dsl.Entity.arg_names(entity)
    positional = Enum.take_while(node.arguments, &(!match?({:option, _, _}, &1)))

    type =
      names
      |> Enum.with_index()
      |> Enum.find_value(fn
        {^type_key, index} -> Enum.at(positional, index)
        _ -> nil
      end)

    type || declaration_option(node, Atom.to_string(type_key)) ||
      entity.schema[type_key][:default]
  end

  defp declaration_option(node, name) do
    options =
      case List.last(node.arguments) do
        options when is_list(options) -> options
        _ -> node.arguments
      end

    Enum.find_value(options, fn
      {:option, key, value} when key in [name, {:symbol, name}, {:string, name}] -> value
      _ -> nil
    end) ||
      Enum.find_value(List.wrap(node.children), fn
        %{name: ^name, arguments: [value]} -> value
        _ -> nil
      end)
  end

  def constraints({:array, type}, 0), do: array_constraints(type)
  def constraints({:array, type}, depth), do: constraints(type, depth - 1)
  def constraints({:new_type, subtype}, 0), do: constraints(subtype, 0)
  def constraints({:source_enum}, 0), do: []
  def constraints(nil, _depth), do: nil
  def constraints(type, 0), do: Ash.Type.constraints(type)
  def constraints(_type, _depth), do: nil

  defp array_constraints({:array, type}), do: [items: array_constraints(type)]

  # Generated new types and enums get the default array schema from use Ash.Type.
  defp array_constraints({:new_type, _}), do: Ash.Type.constraints({:array, :term})
  defp array_constraints({:source_enum}), do: Ash.Type.constraints({:array, :term})
  defp array_constraints(type), do: Ash.Type.array_constraints(type)

  def diagnostics(node, entities, catalog) do
    locations =
      node.constraint_locations ++
        Enum.flat_map(node.children || [], fn
          %{name: "constraints", constraint_locations: locations} -> locations
          _ -> []
        end)

    if locations == [] do
      []
    else
      types = Enum.map(entities, &resolve(declaration_type(node, &1), catalog))

      for {key, depth, line, column, end_column} <- locations,
          types != [],
          Enum.all?(types, &unknown_constraint?(&1, depth, key)) do
        %{
          file: node.file,
          line: line,
          column: column,
          end_column: end_column,
          severity: :error,
          message: "Unknown constraint '#{key}' on the '#{node.name}' declaration"
        }
      end
    end
  end

  defp unknown_constraint?(type, depth, key) do
    case constraints(type, depth) do
      nil -> false
      schema -> !Enum.any?(schema, fn {name, _} -> Atom.to_string(name) == key end)
    end
  end
end
