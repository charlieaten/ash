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
          "new_type" ->
            {:new_type, declaration_type(node, :new_type),
             declaration_option(node, "constraints")}

          "typed_struct" ->
            {:new_type, :struct}

          "enum" ->
            {:source_enum, declaration_option(node, "values")}
        end

      {canonical_name(name), type}
    end
  end

  def embedded_resource(reference, catalog \\ %{}) do
    reference |> resolve(catalog) |> embedded_type()
  end

  defp embedded_type({:array, type}), do: embedded_type(type)
  defp embedded_type({:new_type, type}), do: embedded_type(type)
  defp embedded_type({:embedded_resource, name}), do: name

  defp embedded_type(type) when is_atom(type) and not is_nil(type) do
    case Ash.Type.NewType.subtype_of(type) do
      ^type -> if Ash.Resource.Info.resource?(type) && Ash.Resource.Info.embedded?(type), do: type
      subtype -> embedded_type(subtype)
    end
  end

  defp embedded_type(_type), do: nil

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
        {:ok, {:new_type, subtype, _constraints}} ->
          {:new_type, resolve(subtype, catalog, MapSet.put(seen, name))}

        {:ok, {:new_type, subtype}} ->
          {:new_type, resolve(subtype, catalog, MapSet.put(seen, name))}

        {:ok, {:source_enum, _}} ->
          {:source_enum}

        {:ok, {:embedded_resource, _} = embedded} ->
          embedded

        :error ->
          module(reference)
      end
    end
  end

  def union_members(type, constraints, catalog \\ %{}),
    do: union_members(type, load_options(constraints), catalog, MapSet.new())

  defp union_members({:tuple, [array, item]}, constraints, catalog, seen)
       when array in ["array", {:symbol, "array"}],
       do: union_members({:array, item}, constraints, catalog, seen)

  defp union_members({:array, item}, constraints, catalog, seen),
    do: union_members(item, load_options(constraints["items"]), catalog, seen)

  defp union_members({:symbol, type}, constraints, catalog, seen),
    do: union_members(type, constraints, catalog, seen)

  defp union_members(type, constraints, _catalog, _seen)
       when type in [:union, "union", Ash.Type.Union, "Ash.Type.Union", "Elixir.Ash.Type.Union"] do
    Map.new(load_options(constraints["types"]), fn {name, config} ->
      config = load_options(config)
      {name, %{type: config["type"], constraints: config["constraints"]}}
    end)
  end

  defp union_members(type, constraints, catalog, seen) do
    name = canonical_name(type)

    if !MapSet.member?(seen, name) do
      seen = MapSet.put(seen, name)

      case Map.fetch(catalog, name) do
        {:ok, {:new_type, subtype, defaults}} ->
          union_members(subtype, Map.merge(load_options(defaults), constraints), catalog, seen)

        {:ok, _} ->
          nil

        :error ->
          case module(type) do
            Ash.Type.Union ->
              union_members(Ash.Type.Union, constraints, catalog, seen)

            module when not is_nil(module) ->
              if Ash.Type.NewType.new_type?(module) do
                defaults = load_options(module.subtype_constraints())

                union_members(
                  module.subtype_of(),
                  Map.merge(defaults, constraints),
                  catalog,
                  seen
                )
              end

            nil ->
              nil
          end
      end
    end
  end

  def finite_values(reference, constraints, catalog \\ %{}) do
    finite_values(reference, load_options(constraints), catalog, MapSet.new())
  end

  defp finite_values({:symbol, name}, constraints, catalog, seen),
    do: finite_values(name, constraints, catalog, seen)

  defp finite_values(reference, constraints, catalog, seen) do
    name = canonical_name(reference)

    if MapSet.member?(seen, name) do
      []
    else
      seen = MapSet.put(seen, name)

      case Map.fetch(catalog, name) do
        {:ok, {:source_enum, values}} when is_list(values) ->
          Enum.flat_map(values, &source_enum_values/1)

        {:ok, {:new_type, subtype, defaults}} ->
          finite_values(subtype, Map.merge(constraints, load_options(defaults)), catalog, seen)

        {:ok, _other} ->
          []

        :error ->
          module = module(reference)

          cond do
            is_nil(module) ->
              []

            module == Ash.Type.Boolean ->
              [true, false]

            Ash.Helpers.implements_behaviour?(module, Ash.Type.Enum) ->
              module.values()

            Ash.Type.NewType.new_type?(module) ->
              defaults = load_options(module.subtype_constraints())
              finite_values(module.subtype_of(), Map.merge(constraints, defaults), catalog, seen)

            true ->
              case constraints["one_of"] do
                {:list, values} -> values
                values when is_list(values) -> values
                _ -> []
              end
          end
      end
    end
  end

  defp source_enum_values({:option, key, _metadata}), do: source_enum_values(key)
  defp source_enum_values({:tuple, [value, _metadata]}), do: source_enum_values(value)
  defp source_enum_values({kind, _} = value) when kind in [:symbol, :string], do: [value]
  defp source_enum_values(value) when is_binary(value), do: [{:symbol, value}]
  defp source_enum_values(_value), do: []

  defp load_options({:list, entries}), do: load_options(entries)

  defp load_options(entries) when is_list(entries) do
    entries
    |> Enum.flat_map(fn
      {:option, {kind, name}, value} when kind in [:symbol, :string] -> [{name, value}]
      {:option, name, value} when is_binary(name) -> [{name, value}]
      {name, value} when is_atom(name) -> [{Atom.to_string(name), value}]
      _ -> []
    end)
    |> Map.new()
  end

  defp load_options(_value), do: %{}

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

  def constraint_schema(reference, path, catalog) do
    reference
    |> resolve(catalog)
    |> type_schema()
    |> schema_at(path, catalog)
  end

  defp type_schema({:array, type}),
    do: {array_constraints(type), {:array, type}}

  defp type_schema({:new_type, subtype}), do: type_schema(subtype)
  defp type_schema({:source_enum}), do: {[], nil}
  defp type_schema(nil), do: nil
  defp type_schema(type), do: {Ash.Type.constraints(type), type}

  defp schema_at(nil, _path, _catalog), do: nil
  defp schema_at({schema, _type}, [], _catalog), do: schema

  defp schema_at({_schema, {:array, item}}, [{"items", _} | path], catalog),
    do: schema_at(type_schema(item), path, catalog)

  defp schema_at({schema, type}, [{key, reference} | path], catalog) do
    nested =
      case {type, key, reference, definition(schema, key)} do
        {Ash.Type.Union, "types", _, _} ->
          {[*: [keys: union_arm_schema()]], nil}

        {Ash.Type.Range, "inner_constraints", {"inner_type", reference}, _} ->
          type_schema(resolve(reference, catalog))

        {_, "constraints", {"type", reference}, config} when not is_nil(config) ->
          if match?({:spark_type, Ash.Type, :builtins, _}, definition(schema, "type")[:type]) do
            type_schema(resolve(reference, catalog))
          end

        {_, _, _, config} ->
          if keys = config[:keys], do: {keys, nil}
      end

    schema_at(nested, path, catalog)
  end

  defp definition(schema, key) do
    Enum.find_value(schema, fn {name, config} ->
      if Atom.to_string(name) == key, do: config
    end) || schema[:*]
  end

  # Union's custom validator accepts extra arm options. Expose the native
  # documented keys for completion without rejecting additional options.
  defp union_arm_schema do
    [
      type: [type: Ash.OptionsHelpers.ash_type()],
      constraints: [type: :keyword_list],
      tag: [type: :atom],
      tag_value: [type: :any],
      cast_tag?: [type: :boolean],
      init?: [type: :boolean],
      *: [type: :any]
    ]
  end

  defp array_constraints({:array, type}), do: [items: array_constraints(type)]

  # Generated new types and enums get the default array schema from use Ash.Type.
  defp array_constraints({:new_type, _}), do: Ash.Type.constraints({:array, :term})
  defp array_constraints({:source_enum}), do: Ash.Type.constraints({:array, :term})
  defp array_constraints(type), do: Ash.Type.array_constraints(type)

  def constraint_locations(node) do
    node.constraint_locations ++
      Enum.flat_map(node.children || [], fn
        %{name: name, constraint_locations: locations}
        when name in ["constraints", "default_options"] ->
          locations

        _ ->
          []
      end)
  end

  def typed_struct_fields(nodes) do
    Enum.flat_map(nodes || [], fn
      %{name: "dsl", children: children} ->
        typed_struct_fields(children)

      %{name: "typed_struct", children: children} ->
        for %{name: "field", arguments: [name | _]} = field <- children || [],
            name = field_name(name) do
          {name, field_location(field)}
        end

      _ ->
        []
    end)
  end

  def typed_struct_field_diagnostics(fields) do
    errors = Ash.TypedStruct.Field.name_errors(Enum.map(fields, &elem(&1, 0)))

    for {name, location} <- Enum.uniq(fields),
        message = errors[name] do
      Map.merge(location, %{severity: :error, message: message})
    end
  end

  defp field_name({:symbol, name}), do: name
  defp field_name(name) when is_binary(name), do: name
  defp field_name(_name), do: nil

  defp field_location(%{argument_tokens: [{token, {line, column}} | _], file: file})
       when is_binary(token) do
    %{file: file, line: line, column: column, end_column: column + Parser.utf16_length(token)}
  end

  defp field_location(field), do: Map.take(field, [:file, :line, :column, :end_column])

  def diagnostics(node, entities, catalog) do
    locations = constraint_locations(node)

    if locations == [] do
      []
    else
      types = Enum.map(entities, &declaration_type(node, &1))

      for {key, path, line, column, end_column} <- locations,
          types != [],
          Enum.all?(types, &unknown_constraint?(&1, path, key, catalog)) do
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

  # NewType defers initialization until a consumer uses it. Validate authored
  # literals here so diagnostics still belong to the type when it has no consumers.
  def new_type_list_diagnostics(node, constraints, catalog) do
    reference = declaration_type(node, :new_type)
    locations = constraint_locations(node)

    for {key, path, line, column, end_column} = entry <- locations,
        schema when not is_nil(schema) <- [constraint_schema(reference, path, catalog)],
        config when not is_nil(config) <- [definition(schema, key)],
        type = config[:type],
        list_types = finite_constraint_list_types(type),
        list_types != [],
        {:ok, native_key, value} <- [constraint_value(constraints, path, key)],
        static_constraint_literal?(value),
        {:error, error} <- [Spark.Options.validate_single_value(type, native_key, value)] do
      fallback = %{file: node.file, line: line, column: column, end_column: end_column}

      range =
        case invalid_constraint_literal(list_types, value) do
          {:invalid, member} ->
            authored_constraint_range(node, locations, entry, member) || fallback

          nil ->
            fallback
        end

      Map.merge(range, %{severity: :error, message: Exception.message(error)})
    end
  end

  defp finite_constraint_list_types(type) do
    alternatives = constraint_type_alternatives(type)

    list_items =
      for {wrapper, item} <- alternatives,
          wrapper in [:list, :wrap_list],
          do: item

    if list_items != [] and Enum.all?(alternatives, &finite_constraint_alternative?/1),
      do: Enum.flat_map(list_items, &constraint_type_alternatives/1),
      else: []
  end

  defp constraint_type_alternatives({:or, types}),
    do: Enum.flat_map(types, &constraint_type_alternatives/1)

  defp constraint_type_alternatives(type), do: [type]

  defp finite_constraint_alternative?({wrapper, item}) when wrapper in [:list, :wrap_list],
    do: Enum.all?(constraint_type_alternatives(item), &finite_constraint_scalar?/1)

  defp finite_constraint_alternative?(type), do: finite_constraint_scalar?(type)

  defp finite_constraint_scalar?({kind, values}) when kind in [:in, :one_of],
    do: is_list(values)

  defp finite_constraint_scalar?({:literal, _}), do: true
  defp finite_constraint_scalar?(:boolean), do: true
  defp finite_constraint_scalar?(_type), do: false

  defp constraint_value(options, [{parent, _} | path], key) do
    with {:ok, _parent, nested} <- constraint_value(options, [], parent) do
      constraint_value(nested, path, key)
    end
  end

  defp constraint_value(options, [], key) when is_list(options) do
    Enum.find_value(options, :error, fn
      {option, value} when is_atom(option) ->
        if Atom.to_string(option) == key, do: {:ok, option, value}

      _ ->
        nil
    end)
  end

  defp constraint_value(_options, _path, _key), do: :error

  defp static_constraint_literal?(values) when is_list(values),
    do: Enum.all?(values, &static_constraint_scalar?/1)

  defp static_constraint_literal?(value), do: static_constraint_scalar?(value)

  defp static_constraint_scalar?(value),
    do: is_atom(value) or is_binary(value) or is_number(value)

  defp invalid_constraint_literal(list_types, values) when is_list(values) do
    Enum.find_value(values, fn value ->
      if Enum.all?(list_types, fn type ->
           match?({:error, _}, Spark.Options.validate_single_value(type, :constraint, value))
         end),
         do: {:invalid, value}
    end)
  end

  defp invalid_constraint_literal(_list_types, value), do: {:invalid, value}

  defp authored_constraint_range(node, locations, {_, parents, line, column, end_column}, value) do
    stop =
      locations
      |> Enum.filter(fn {_, other_parents, next_line, next_column, _} ->
        {next_line, next_column} > {line, column} and length(other_parents) <= length(parents)
      end)
      |> Enum.map(fn {_, _, next_line, next_column, _} -> {next_line, next_column} end)
      |> Enum.min(fn -> nil end)

    [node | List.wrap(node.children)]
    |> Enum.flat_map(& &1.expression_reference_tokens)
    |> Enum.find_value(fn {spelling, {value_line, value_column} = position} ->
      if position >= {line, end_column} and (is_nil(stop) or position < stop) and
           matches_constraint_literal?(spelling, value, node.file, position) do
        %{
          file: node.file,
          line: value_line,
          column: value_column,
          end_column: value_column + Parser.utf16_length(spelling)
        }
      end
    end)
  end

  defp matches_constraint_literal?(":" <> _ = text, value, file, position) when is_atom(value),
    do: Parser.symbol!(text, file, position) == {:symbol, Atom.to_string(value)}

  defp matches_constraint_literal?(<<34, _::binary>> = text, value, file, position)
       when is_binary(value),
       do: Parser.string!(text, file, position) == value

  defp matches_constraint_literal?(text, value, _file, _position) when is_atom(value),
    do: text == Atom.to_string(value)

  defp matches_constraint_literal?(text, value, _file, _position) when is_number(value),
    do: Parser.number(text) == {:ok, value}

  defp matches_constraint_literal?(_text, _value, _file, _position), do: false

  defp unknown_constraint?(reference, path, key, catalog) do
    case constraint_schema(reference, path, catalog) do
      nil -> false
      schema -> is_nil(definition(schema, key))
    end
  end
end
