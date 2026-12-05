# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Types do
  @moduledoc false

  alias Ash.SparkFile.Aliases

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

  def constraints({:array, type}, 0), do: Ash.Type.array_constraints(type)
  def constraints({:array, type}, depth), do: constraints(type, depth - 1)
  def constraints(nil, _depth), do: nil
  def constraints(type, 0), do: Ash.Type.constraints(type)
  def constraints(_type, _depth), do: nil

  def diagnostics(node, entities) do
    locations =
      node.constraint_locations ++
        Enum.flat_map(node.children || [], fn
          %{name: "constraints", constraint_locations: locations} -> locations
          _ -> []
        end)

    if locations == [] do
      []
    else
      types = Enum.map(entities, &module(declaration_type(node, &1)))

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
