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

  def result_fields(type, constraints, project),
    do: declared_result_fields(type, constraints, project) || %{}

  def declared_result_fields(type, constraints, project) do
    declarations =
      for %{name: kind, arguments: [name | _]} = node <- project,
          kind in ["new_type", "typed_struct"] ||
            (kind == "fragment" and match?([_, "for", "typed_struct"], node.arguments)),
          into: %{},
          do: {canonical_name(name), node}

    result_fields(type, load_options(constraints), declarations, MapSet.new())
  end

  defp result_fields({:symbol, name}, constraints, declarations, seen),
    do: result_fields(name, constraints, declarations, seen)

  defp result_fields(type, constraints, declarations, seen) do
    name = canonical_name(type)

    if MapSet.member?(seen, name) do
      nil
    else
      seen = MapSet.put(seen, name)

      case Map.get(declarations, name) do
        %{name: kind, children: children} = node when kind in ["typed_struct", "fragment"] ->
          inherited =
            Enum.reduce(Parser.resource_fragments(node), %{}, fn fragment, fields ->
              Map.merge(fields, result_fields(fragment, %{}, declarations, seen) || %{})
            end)

          Map.merge(inherited, result_struct_fields(children))

        %{name: "new_type"} = node ->
          defaults = load_options(declaration_option(node, "constraints"))

          result_fields(
            declaration_type(node, :new_type),
            Map.merge(constraints, defaults),
            declarations,
            seen
          )

        nil ->
          compiled_result_fields(module(type), constraints, declarations, seen)
      end
    end
  end

  defp result_struct_fields(nodes) do
    Enum.reduce(nodes || [], %{}, fn
      %{name: "dsl", children: children}, fields ->
        Map.merge(fields, result_struct_fields(children))

      %{name: "typed_struct", children: children}, fields ->
        Enum.reduce(children || [], fields, fn
          %{name: "field", arguments: [value, type | _]} = node, fields ->
            if name = field_name(value),
              do: Map.put(fields, name, %{type: type, node: node}),
              else: fields

          _, fields ->
            fields
        end)

      _, fields ->
        fields
    end)
  end

  defp compiled_result_fields(type, constraints, declarations, seen)
       when type in [Ash.Type.Map, Ash.Type.Struct] do
    fields =
      if Map.has_key?(constraints, "fields") do
        for {name, metadata} <- load_options(constraints["fields"]),
            %{"type" => type} = options <- [load_options(metadata)],
            into: %{} do
          {name, %{type: type, description: result_description(options["description"])}}
        end
      end

    if type == Ash.Type.Struct and constraints["instance_of"] do
      case result_fields(constraints["instance_of"], %{}, declarations, seen) do
        nil -> fields
        inherited -> Map.merge(inherited, fields || %{})
      end
    else
      fields
    end
  end

  defp compiled_result_fields(nil, _constraints, _declarations, _seen), do: nil

  defp compiled_result_fields(type, constraints, declarations, seen) do
    cond do
      Spark.Dsl.is?(type, Ash.TypedStruct) ->
        Map.new(Ash.TypedStruct.Info.fields(type), &{to_string(&1.name), &1})

      Ash.Resource.Info.resource?(type) && Ash.Resource.Info.embedded?(type) ->
        Map.new(Ash.Resource.Info.attributes(type), &{to_string(&1.name), &1})

      Ash.Type.NewType.new_type?(type) ->
        defaults = load_options(type.subtype_constraints())
        result_fields(type.subtype_of(), Map.merge(constraints, defaults), declarations, seen)

      true ->
        nil
    end
  end

  defp result_description({:string, description}), do: description
  defp result_description(description) when is_binary(description), do: description
  defp result_description(_description), do: nil

  def finite_values(reference, constraints, catalog \\ %{}) do
    finite_values(reference, constraints, catalog, 0)
  end

  def finite_values(reference, constraints, catalog, depth) do
    finite_values(reference, load_options(constraints), catalog, depth, MapSet.new())
  end

  defp finite_values({:symbol, name}, constraints, catalog, depth, seen),
    do: finite_values(name, constraints, catalog, depth, seen)

  defp finite_values({:tuple, [array, item]}, constraints, catalog, depth, seen)
       when array in ["array", {:symbol, "array"}],
       do: finite_values({:array, item}, constraints, catalog, depth, seen)

  defp finite_values({:array, item}, constraints, catalog, depth, seen) when depth > 0,
    do: finite_values(item, load_options(constraints["items"]), catalog, depth - 1, seen)

  defp finite_values({:array, _}, _constraints, _catalog, _depth, _seen), do: []

  defp finite_values(reference, constraints, catalog, depth, seen) do
    name = canonical_name(reference)

    if MapSet.member?(seen, name) do
      []
    else
      seen = MapSet.put(seen, name)

      case Map.fetch(catalog, name) do
        {:ok, {:source_enum, values}} when depth == 0 and is_list(values) ->
          Enum.flat_map(values, &source_enum_values/1)

        {:ok, {:new_type, subtype, defaults}} ->
          finite_values(
            subtype,
            Map.merge(constraints, load_options(defaults)),
            catalog,
            depth,
            seen
          )

        {:ok, _other} ->
          []

        :error ->
          module = module(reference)

          cond do
            is_nil(module) ->
              []

            match?({:array, _}, module) ->
              finite_values(module, constraints, catalog, depth, seen)

            depth == 0 and module == Ash.Type.Boolean ->
              [true, false]

            depth == 0 and Ash.Helpers.implements_behaviour?(module, Ash.Type.Enum) ->
              module.values()

            Ash.Type.NewType.new_type?(module) ->
              defaults = load_options(module.subtype_constraints())

              finite_values(
                module.subtype_of(),
                Map.merge(constraints, defaults),
                catalog,
                depth,
                seen
              )

            depth == 0 ->
              case constraints["one_of"] do
                {:list, values} -> values
                values when is_list(values) -> values
                _ -> []
              end

            true ->
              []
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

  @composite_types [Ash.Type.Map, Ash.Type.Keyword, Ash.Type.Struct, Ash.Type.Tuple]

  defp range_type_reference({:tuple, [array, type]}, catalog)
       when array in ["array", {:symbol, "array"}],
       do: {:array, range_type_reference(type, catalog)}

  defp range_type_reference(reference, catalog) when is_binary(reference) do
    name = "Elixir." <> canonical_name(reference)
    if Map.has_key?(catalog, name), do: name, else: module(reference)
  end

  defp range_type_reference(reference, _catalog), do: resolve(reference, %{})

  def declaration_constraints(node), do: declaration_option(node, "constraints")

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
        %{name: ^name, arguments: [{:option, _, _} | _] = options} -> options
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
  def new_type_constraint_diagnostics(node, constraints, catalog, range_types) do
    reference = declaration_type(node, :new_type)

    ranges = constraint_value_ranges(node)
    locations = constraint_locations(node)

    case literal_constraint_diagnostics(node, reference, constraints, catalog, locations, ranges) do
      [] ->
        node
        |> range_constraint_diagnostic(
          range_type_reference(reference, range_types),
          constraints || [],
          range_types
        )
        |> List.wrap()

      diagnostics ->
        diagnostics
    end
  end

  defp range_constraint_diagnostic(node, type, constraints, catalog) do
    case range_constraint_error(type, constraints, [], catalog) do
      {:error, path, message} ->
        {line, column, end_column} =
          constraint_diagnostic_range(
            node,
            constraint_locations(node),
            constraint_value_ranges(node),
            path
          )

        %{
          file: node.file,
          line: line,
          column: column,
          end_column: end_column,
          severity: :error,
          message: message
        }

      nil ->
        nil
    end
  end

  def constraint_value_ranges(node) do
    Enum.reduce(List.wrap(node.children), node.constraint_value_ranges, fn child, ranges ->
      Map.merge(ranges, child.constraint_value_ranges)
    end)
  end

  def authored_constraint_values(node, constraints) do
    for {key, path, _, _, _} = location <- constraint_locations(node),
        {:ok, _, quoted} <- [constraint_value(constraints, path, key)],
        Macro.quoted_literal?(quoted),
        {value, _} = Code.eval_quoted(quoted),
        into: %{} do
      {location, value}
    end
  rescue
    _ -> %{}
  end

  defp literal_constraint_diagnostics(node, reference, constraints, catalog, locations, ranges) do
    for {key, path, line, column, end_column} <- locations,
        schema when not is_nil(schema) <- [constraint_schema(reference, path, catalog)],
        config when not is_nil(config) <- [definition(schema, key)],
        type = config[:type],
        static_constraint_type?(type),
        {:ok, native_key, value} <- [constraint_value(constraints, path, key)],
        static_constraint_literal?(value),
        {:error, error} <- [Spark.Options.validate_single_value(type, native_key, value)] do
      {value_range, members} = Map.get(ranges, {line, column}, {{line, column, end_column}, []})

      {line, column, end_column} =
        case invalid_constraint_member(type, value) do
          nil -> value_range
          index -> Enum.at(members, index, value_range)
        end

      %{
        file: node.file,
        line: line,
        column: column,
        end_column: end_column,
        severity: :error,
        message: Exception.message(error)
      }
    end
  end

  defp range_constraint_error({:array, type}, constraints, path, catalog)
       when is_list(constraints) do
    if Keyword.keyword?(constraints) do
      range_constraint_error(
        type,
        Keyword.get(constraints, :items, []),
        path ++ [:items],
        catalog
      )
    end
  end

  defp range_constraint_error(Ash.Type.Union, constraints, path, catalog)
       when is_list(constraints) do
    with true <- Keyword.keyword?(constraints),
         arms when is_list(arms) <- constraints[:types],
         true <- Keyword.keyword?(arms) do
      # Union's schema normalizes arms using Keyword.put/3 before initialization.
      arms =
        Enum.reduce(arms, [], fn {name, options}, arms -> Keyword.put(arms, name, options) end)

      nested_range_constraint_error(arms, path ++ [:types], catalog)
    else
      _ -> nil
    end
  end

  defp range_constraint_error(type, constraints, path, catalog)
       when type in @composite_types and is_list(constraints) do
    with true <- Keyword.keyword?(constraints),
         fields when is_list(fields) <- constraints[:fields],
         true <-
           Keyword.keyword?(fields) and Keyword.keys(fields) == Enum.uniq(Keyword.keys(fields)) do
      nested_range_constraint_error(fields, path ++ [:fields], catalog)
    else
      _ -> nil
    end
  end

  defp range_constraint_error(Ash.Type.Range, quoted, path, _catalog) do
    if Macro.quoted_literal?(quoted) do
      {constraints, _} = Code.eval_quoted(quoted)

      if Keyword.keyword?(constraints) and builtin_range_inner_type?(constraints[:inner_type]) do
        case Spark.Options.validate(constraints, Ash.Type.Range.constraints()) do
          {:ok, constraints} ->
            case Ash.Type.Range.init_with_constraint_path(constraints) do
              {:ok, _} -> nil
              {:error, keys, message} -> {:error, path ++ keys, message}
            end

          {:error, %Spark.Options.ValidationError{key: key, keys_path: keys} = error} ->
            {:error, path ++ keys ++ List.wrap(key), Exception.format(:error, error)}
        end
      end
    end
  end

  defp range_constraint_error(type, constraints, path, catalog) when is_list(constraints) do
    with {options, catalog} when is_list(options) <- Map.pop(catalog, range_type_name(type)),
         false <- Keyword.get(options, :lazy_init?, false),
         fixed = options[:constraints] || [],
         true <- Keyword.keyword?(constraints) and Keyword.keyword?(fixed),
         {:ok, subtype} <- literal_type(options[:subtype_of]),
         # NewType's default merge gives declaration-level constraints priority.
         merged = Keyword.merge(constraints, fixed),
         {:error, keys, message} <-
           range_constraint_error(subtype, merged, path, catalog) do
      {:error, keys, Exception.format(:error, message)}
    else
      _ -> nil
    end
  end

  defp range_constraint_error(_type, _constraints, _path, _catalog), do: nil

  defp nested_range_constraint_error(entries, path, catalog) do
    Enum.find_value(entries, fn {name, options} ->
      with true <- Keyword.keyword?(options),
           init? when init? not in [false, nil] <- Keyword.get(options, :init?, true),
           {:ok, type} <- literal_type(options[:type]) do
        range_constraint_error(
          type,
          options[:constraints] || [],
          path ++ [name, :constraints],
          catalog
        )
      else
        _ -> nil
      end
    end)
  end

  defp range_type_name(type) when is_atom(type), do: Atom.to_string(type)
  defp range_type_name(type), do: type

  defp literal_type(quoted) do
    if Macro.quoted_literal?(quoted) do
      {type, _} = Code.eval_quoted(quoted)
      {:ok, Ash.Type.get_type(type)}
    end
  end

  # Range initialization invokes constraints and casts on the inner type.
  # Only initialize it here when that type is provided by core Ash.
  defp builtin_range_inner_type?(nil), do: true

  defp builtin_range_inner_type?(type) do
    Ash.Type.get_type(type) in Ash.Type.Registry.builtin_types()
  end

  defp constraint_diagnostic_range(node, locations, ranges, path) do
    keys = Enum.map(path, &to_string/1)

    Enum.find_value(locations, fn {key, parents, line, column, last} ->
      if Enum.map(parents, &elem(&1, 0)) ++ [key] == keys do
        {range, _members} = Map.get(ranges, {line, column}, {{line, column, last}, []})
        range
      end
    end) ||
      case Enum.find(List.wrap(node.children), &(&1.name == "constraints")) do
        nil -> {node.line, node.column, node.end_column}
        option -> {option.line, option.column, option.end_column}
      end
  end

  # These schema validators operate on literals without running application
  # callbacks or initializing a type referenced by its constraints.
  defp static_constraint_type?(type)
       when type in [
              :atom,
              :boolean,
              :float,
              :integer,
              :non_neg_integer,
              :number,
              :pos_integer,
              :regex_as_mfa,
              :string
            ],
       do: true

  defp static_constraint_type?({kind, values}) when kind in [:in, :one_of], do: is_list(values)
  defp static_constraint_type?({:literal, _}), do: true

  defp static_constraint_type?({kind, type}) when kind in [:list, :wrap_list],
    do: static_constraint_type?(type)

  defp static_constraint_type?({:or, types}), do: Enum.all?(types, &static_constraint_type?/1)

  defp static_constraint_type?({:custom, module, function, []})
       when {module, function} in [
              {Ash.Type.Decimal, :decimal},
              {Ash.Type.Float, :float},
              {Ash.Type.Integer, :integer}
            ],
       do: true

  defp static_constraint_type?(_type), do: false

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

  defp invalid_constraint_member(type, values) when is_list(values) do
    member_types = constraint_member_types(type)

    if member_types != [] do
      Enum.find_index(values, fn value ->
        Enum.all?(member_types, fn type ->
          match?({:error, _}, Spark.Options.validate_single_value(type, :constraint, value))
        end)
      end)
    end
  end

  defp invalid_constraint_member(_type, _value), do: nil

  defp constraint_member_types({kind, type}) when kind in [:list, :wrap_list], do: [type]
  defp constraint_member_types({:or, types}), do: Enum.flat_map(types, &constraint_member_types/1)
  defp constraint_member_types(_type), do: []

  defp unknown_constraint?(reference, path, key, catalog) do
    case constraint_schema(reference, path, catalog) do
      nil -> false
      schema -> is_nil(definition(schema, key))
    end
  end
end
