# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.ExpressionDiagnostics do
  @moduledoc false

  alias Ash.Error.Invalid.{NoSuchAction, NoSuchInput, NoSuchResource}

  alias Ash.Error.Query.{
    InvalidCalculationArgument,
    InvalidExpression,
    InvalidFilterReference,
    InvalidLoad,
    InvalidSortOrder,
    MissingAggregateReadArguments,
    NoReadAction,
    NoSuchAttribute,
    NoSuchField,
    NoSuchFilterPredicate,
    NoSuchFunction,
    NoSuchRelationship,
    UnsortableField
  }

  alias Ash.Resource.{Aggregate, Calculation, Change, Info, Preparation, Validation}
  alias Ash.Resource.Actions.{Action, Create, Destroy, Emit, PipeThrough, Read, Update}
  alias Ash.Resource.Preparation.Build
  alias Ash.Resource.Validation.Compare
  alias Ash.SparkFile.{ActionGuards, Aliases, Behaviors, Expression, Literal, Parser, Types}
  alias Ash.SparkFile.Parser.Node
  alias Spark.Dsl.Entity

  require Literal

  @sort_options [:sort, :sort_input, :default_sort, :distinct_sort, :distinct]
  @selection_options [:select, :deselect, :ensure_selected]

  def scope(%Node{name: "resource", children: nodes}, module, fragments),
    do: {:resource, module, fragments, expression_nodes(nodes)}

  def scope(
        %Node{name: "fragment", arguments: [_, "for", "resource"], children: nodes},
        module,
        _
      ),
      do: {:fragment, module, expression_nodes(nodes)}

  def scope(_node, _module, _fragments), do: nil

  def check(scopes) do
    fragments = for {:fragment, module, nodes} <- scopes, into: %{}, do: {module, nodes}

    for {:resource, resource, attachments, nodes} <- scopes,
        {node, owner} <- sourced_nodes(resource, nodes, attachments, fragments),
        node.name != "base_filter" or owner == base_filter_owner(resource, attachments),
        {node, expression, target, parents} <- expressions(node, resource),
        diagnostic <- check_expression(node, expression, target, parents),
        uniq: true,
        do: diagnostic
  end

  def check_expression(source, expression, resource, parents \\ []) do
    expression_diagnostics(source, expression, resource, parents, true)
  end

  def behavior_errors(locations, generated_file) do
    entries = Map.new(Enum.flat_map(locations, & &1.entries), &{&1.first, &1})

    behavior_errors =
      for %{expression_scope: {:resource, resource, _, _}} <- locations,
          {entity, arguments} <- behavior_expression_contexts(resource, entries, generated_file),
          {slot, expression, target, parents} <- behavior_expressions(entity, resource),
          source = behavior_expression_source(entity, slot, entries, generated_file),
          source = expression_arguments(source, arguments),
          diagnostic <- check_authored_expression(source, expression, target, parents),
          uniq: true,
          do: diagnostic

    behavior_errors ++ atomic_set_errors(locations, entries, generated_file)
  end

  defp atomic_set_errors(locations, entries, generated_file) do
    for %{expression_scope: {:resource, resource, _, _}} <- locations,
        %Create{name: action, changes: changes} <- Info.actions(resource),
        %Change{change: {Change.AtomicSet, options}} = change <-
          changes ++ Info.changes(resource, :create),
        ActionGuards.possible?(change.where, action),
        options[:cast_atomic?],
        source = behavior_expression_source(change, :change, entries, generated_file),
        {:error, message, expression} <-
          [Ash.Changeset.validate_atomic_set_expr(resource, options[:expr])],
        range =
          atomic_set_error_range(source, expression) ||
            Map.take(source, [:line, :column, :end_column]),
        uniq: true do
      Map.merge(range, %{file: source.file, severity: :error, message: message})
    end
  end

  defp atomic_set_error_range(source, %Ash.Query.Exists{}),
    do: expression_call_range(source, :exists)

  defp atomic_set_error_range(source, %Ash.Query.Ref{relationship_path: [relationship | _]}),
    do: reference_range(source, relationship, [], :prefix)

  defp atomic_set_error_range(source, %Ash.Query.Ref{attribute: %{name: name}}),
    do: reference_range(source, name, [], :exact)

  defp atomic_set_error_range(source, %Ash.Query.Ref{attribute: name}) when is_atom(name),
    do: reference_range(source, name, [], :exact)

  defp atomic_set_error_range(_source, _expression), do: nil

  defp behavior_expression_source(entity, {:build, option, occurrence}, entries, generated_file) do
    entity
    |> option_annotation(:preparation)
    |> build_option_source(entries, generated_file, option, occurrence)
  end

  defp behavior_expression_source(entity, key, entries, generated_file) do
    entity
    |> option_annotation(key)
    |> expression_source(entries, generated_file)
  end

  defp expression_arguments(nil, _arguments), do: nil
  defp expression_arguments(source, []), do: source

  defp expression_arguments(source, arguments),
    do: Map.put(source, :expression_arguments, arguments)

  def check_authored_expression(source, expression, resource, parents \\ [])

  def check_authored_expression(nil, _expression, _resource, _parents), do: []

  def check_authored_expression(source, expression, resource, parents) do
    expression_diagnostics(source, expression, resource, parents, false)
  end

  defp expression_diagnostics(nil, _expression, _resource, _parents, _fallback?), do: []

  defp expression_diagnostics(source, expression, resource, parents, fallback?) do
    errors = List.wrap(expression_diagnostic(source, expression, resource, parents, fallback?))

    errors ++ argument_warnings(source, resource, parents, errors == [])
  end

  defp argument_warnings(source, resource, parents, check_positional?) do
    arguments = Map.get(source, :expression_arguments, [])

    for entry <- [source | List.wrap(Map.get(source, :children))],
        {scopes, {{path, name}, arity, slots, operands}} <-
          Map.get(entry, :expression_argument_calls, []),
        [scope | ancestors] <- [
          Enum.reduce(scopes, [resource | parents], &keyword_resource_scope/2)
        ],
        target = Info.related(scope, path),
        signatures = call_signatures(name, arity, target),
        signatures != [],
        context = {[target | ancestors], arguments},
        {{line, column, last}, message} <-
          call_warnings(name, slots, operands, signatures, context, check_positional?) do
      %{
        file: source.file,
        line: line,
        column: column,
        end_column: last,
        severity: :warning,
        message: message
      }
    end
  end

  defp call_warnings(name, slots, operands, signatures, context, check_positional?) do
    keyword =
      for {index, options} <- slots,
          schemas = Enum.map(signatures, &keyword_fields(Enum.at(&1, index))),
          Enum.all?(schemas, &(&1 != [])),
          {key, key_range, literal, value_range} <- options,
          warning <- keyword_warning(name, key, literal, key_range, value_range, schemas, context),
          do: warning

    if check_positional? do
      keyword_positions = MapSet.new(slots, &elem(&1, 0))
      keyword ++ positional_warnings(name, operands, signatures, keyword_positions, context)
    else
      keyword
    end
  end

  defp positional_warnings(name, operands, signatures, keyword_positions, context) do
    for {{operand, range}, index} <- Enum.with_index(operands),
        not is_nil(range) and not MapSet.member?(keyword_positions, index),
        value = keyword_value(operand, context),
        value != :unknown,
        types = signatures |> Enum.map(&Enum.at(&1, index)) |> Enum.uniq(),
        not Enum.any?(types, &cast_positional_argument?(&1, value)) do
      expected = Enum.map_join(types, " or ", &inspect/1)
      {range, "Argument #{index + 1} to expression function `#{name}` expects #{expected}."}
    end
  end

  defp cast_positional_argument?(type, {:literal, value}),
    do: cast_positional_argument?(type, value)

  defp cast_positional_argument?(type, value) do
    not is_nil(
      Ash.Query.Function.try_cast_arguments([type], [value], validate_expression_types?: true)
    )
  end

  defp keyword_resource_scope(:parent, [_current | parents]), do: parents

  defp keyword_resource_scope({:aggregate_origin, path}, [current | _]) do
    case Info.related(current, path) do
      nil -> []
      parent -> [parent]
    end
  end

  defp keyword_resource_scope({:related, path}, [current | _] = stack) do
    case Info.related(current, path) do
      nil -> []
      target -> [target | stack]
    end
  end

  defp keyword_resource_scope({:module, target}, [_ | _] = stack) do
    case Aliases.compiled_module(target) do
      nil -> []
      module -> if Info.resource?(module), do: [module | stack], else: []
    end
  end

  defp keyword_resource_scope(_scope, _stack), do: []

  defp call_signatures(_name, _arity, nil), do: []

  defp call_signatures(name, arity, target) do
    # A single keyword list may resolve to a resource calculation first.
    if arity != 1 or is_nil(Info.calculation(target, name)) do
      custom =
        case Ash.Filter.custom_expression_module(name) do
          nil -> []
          module -> module.arguments()
        end

      ordinary =
        case Ash.Filter.get_function(name, target, false) do
          nil -> []
          module -> Ash.Query.Function.argument_signatures(module)
        end

      # Ash tries the custom expression first, then the ordinary function.
      # An untyped fallback makes the keyword options ambiguous.
      if is_list(ordinary), do: Enum.filter(custom ++ ordinary, &(length(&1) == arity)), else: []
    else
      []
    end
  end

  defp keyword_fields({:keyword, constraints}), do: Keyword.get(constraints, :fields, [])
  defp keyword_fields(_type), do: []

  defp keyword_warning(name, key, value, key_range, value_range, schemas, scope) do
    definitions =
      for schema <- schemas,
          {field, definition} <- schema,
          Atom.to_string(field) == key,
          do: definition

    case definitions do
      [] ->
        [{key_range, "Unknown option `#{key}` for expression function `#{name}`."}]

      definitions ->
        types = Enum.map(definitions, & &1[:type]) |> Enum.uniq()

        typed_value = keyword_value(value, scope)

        if Enum.all?(definitions, &invalid_keyword_value?(typed_value, &1)) do
          expected = Enum.map_join(types, " or ", &inspect/1)

          [
            {value_range,
             "Option `#{key}` for expression function `#{name}` expects #{expected}."}
          ]
        else
          []
        end
    end
  end

  defp keyword_value(value, scope) do
    case static_keyword_value(value) do
      {:ok, value} -> {:literal, value}
      :dynamic -> keyword_reference(value, scope)
    end
  rescue
    # An authored symbol may be missing from the running compiler.
    ArgumentError -> :unknown
  end

  defp invalid_keyword_value?({:literal, nil}, definition), do: definition[:allow_nil?] == false

  defp invalid_keyword_value?({:literal, value}, definition),
    do: not valid_keyword_type?(value, definition)

  defp invalid_keyword_value?(%Ash.Query.Ref{} = value, definition),
    do: not Ash.Query.Function.compatible_expr_type?(value, definition[:type] || :any)

  defp invalid_keyword_value?(:unknown, _definition), do: false

  defp keyword_reference({:reference, ["arg", name]}, {_resources, arguments}),
    do: keyword_argument_reference(name, arguments)

  defp keyword_reference({:reference, [scope, _ | _]}, _context)
       when scope in ["arg", "actor", "context"],
       do: :unknown

  defp keyword_reference({:reference, [_ | _] = names}, {[resource | _], _arguments}),
    do: keyword_field_reference(resource, names)

  defp keyword_reference({:call, "arg", [{kind, name}]}, {_resources, arguments})
       when kind in [:symbol, :literal, :string] and is_binary(name),
       do: keyword_argument_reference(name, arguments)

  defp keyword_reference({:call, name, [value]}, {[_current | ancestors], arguments})
       when name in ["parent", "source", "parent_expr"],
       do: keyword_reference(value, {ancestors, arguments})

  defp keyword_reference({:call, "ref", [{:symbol, name}]}, {[resource | _], _arguments}),
    do: keyword_field_reference(resource, [name])

  defp keyword_reference({:call, "atomic_ref", [{:symbol, name}]}, {[resource | _], _arguments}) do
    case Info.attribute(resource, name) do
      nil -> :unknown
      attribute -> %Ash.Query.Ref{attribute: attribute}
    end
  end

  defp keyword_reference(
         {:call, "ref", [{:list, []}, {:symbol, name}]},
         {[resource | _], _arguments}
       ),
       do: keyword_field_reference(resource, [name])

  defp keyword_reference(
         {:call, "ref", [{:list, _} = path, {:symbol, name}]},
         {[resource | _], _arguments}
       ) do
    case Parser.expression_target(path) do
      {:path, relationships} -> keyword_field_reference(resource, relationships ++ [name])
      _ -> :unknown
    end
  end

  defp keyword_reference({:operator, :|>, value, {:call, "call", [target | operands]}}, scope),
    do: keyword_reference({:call, "call", [target, value | operands]}, scope)

  defp keyword_reference({:operator, :|>, value, {:call, name, operands}}, scope),
    do: keyword_reference({:call, name, [value | operands]}, scope)

  defp keyword_reference({:operator, operator, left, right}, scope) do
    case Ash.Filter.get_operator(operator) do
      nil -> :unknown
      module -> keyword_result_type(module, [left, right], scope)
    end
  end

  defp keyword_reference({:call, "call", [{kind, _} = target | operands]}, scope)
       when kind in [:symbol, :quoted_call_target],
       do: keyword_function_type(Parser.explicit_expression_path(target), operands, scope)

  defp keyword_reference({:call, name, operands}, scope) do
    {path, [function]} = name |> String.split(".") |> Enum.split(-1)
    keyword_function_type({path, function}, operands, scope)
  end

  defp keyword_reference(_value, _scope), do: :unknown

  defp keyword_argument_reference(name, arguments) do
    case Enum.find(arguments, &(Atom.to_string(&1.name) == name)) do
      nil -> :unknown
      argument -> %Ash.Query.Ref{attribute: argument}
    end
  end

  defp keyword_function_type({path, name}, operands, {[resource | ancestors], arguments}) do
    case Info.related(resource, path) do
      nil ->
        :unknown

      target ->
        operands = Expression.group_keyword_arguments(operands)
        scope = {[target | ancestors], arguments}

        case keyword_calculation(target, name, operands) do
          %{type: _} = calculation -> %Ash.Query.Ref{attribute: calculation}
          nil -> keyword_named_function_type(target, name, operands, scope)
        end
    end
  end

  defp keyword_function_type(_function, _operands, _scope), do: :unknown

  defp keyword_calculation(resource, name, operands) do
    if Expression.keyword_arguments?(operands), do: Info.calculation(resource, name)
  end

  defp keyword_named_function_type(resource, name, operands, scope) do
    # Custom expressions choose their implementation at hydration time.
    # Infer from declared signatures without evaluating a host callback.
    with nil <- Ash.Filter.custom_expression_module(name),
         function when not is_nil(function) <- Ash.Filter.get_function(name, resource, false) do
      keyword_result_type(function, operands, scope)
    else
      _ -> :unknown
    end
  end

  defp keyword_result_type(function, operands, scope) do
    values =
      Enum.map(operands, fn operand ->
        case keyword_value(operand, scope) do
          {:literal, value} -> value
          other -> other
        end
      end)

    Expression.function_result_reference(function, values)
  end

  defp keyword_field_reference(resource, names) do
    {name, path} = List.pop_at(names, -1)

    with target when not is_nil(target) <- Info.related(resource, path) do
      case Info.field(target, name) do
        %Ash.Resource.Aggregate{} = aggregate ->
          case Ash.Query.Aggregate.aggregate_type(target, aggregate) do
            {:ok, type, constraints} ->
              %Ash.Query.Ref{attribute: %{type: type, constraints: constraints}}

            _ ->
              :unknown
          end

        %{type: _} = field ->
          %Ash.Query.Ref{attribute: field}

        _ ->
          :unknown
      end
    else
      nil -> :unknown
    end
  end

  defp static_keyword_value({:literal, value}), do: {:ok, value}
  defp static_keyword_value({:symbol, name}), do: {:ok, String.to_existing_atom(name)}

  defp static_keyword_value({:pin, value}), do: static_keyword_value(value)

  defp static_keyword_value({:call, name, values}) when Literal.is_constructor(name) do
    case Literal.static_constructor_value(name, values) do
      {:ok, value} -> {:ok, value}
      :unknown -> :dynamic
    end
  end

  defp static_keyword_value({container, entries}) when container in [:list, :tuple, :map] do
    case static_keyword_entries(entries, []) do
      {:ok, values} when container == :tuple -> {:ok, List.to_tuple(values)}
      {:ok, values} when container == :map -> {:ok, Map.new(values)}
      result -> result
    end
  end

  defp static_keyword_value({:option, key, value}) when is_binary(key),
    do: static_keyword_value({:entry, {:symbol, key}, value})

  defp static_keyword_value({:option, {kind, key}, value}) when kind in [:string, :symbol],
    do: static_keyword_value({:entry, {:symbol, key}, value})

  defp static_keyword_value({:entry, key, value}) do
    with {:ok, key} <- static_keyword_value(key),
         {:ok, value} <- static_keyword_value(value),
         do: {:ok, {key, value}}
  end

  defp static_keyword_value(_value), do: :dynamic

  defp static_keyword_entries([], accumulated), do: {:ok, Enum.reverse(accumulated)}

  defp static_keyword_entries([entry | remaining], accumulated) do
    case static_keyword_value(entry) do
      {:ok, value} -> static_keyword_entries(remaining, [value | accumulated])
      :dynamic -> :dynamic
    end
  end

  defp valid_keyword_type?(value, definition) do
    type = definition[:type] || :any
    constraints = definition[:constraints] || []
    Ash.Query.Type.try_cast(value, type, constraints) == {:ok, value}
  end

  defp expression_diagnostic(source, expression, resource, parents, fallback?) do
    case hydrate(expression, resource, parents) do
      {:error, errors} ->
        Enum.find_value(List.wrap(errors), fn error ->
          if editor_error?(error) do
            range =
              cast_argument_range(source, error, resource, parents) || error_range(source, error) ||
                if(fallback?, do: Map.take(source, [:line, :column, :end_column]))

            if range do
              Map.merge(range, %{
                file: source.file,
                severity: :error,
                message: Exception.message(error)
              })
            end
          end
        end)

      {:ok, hydrated} ->
        if Enum.any?(
             tokens(source, :expression_call_tokens),
             &(elem(&1, 0) == "custom_aggregate")
           ) do
          hydrated
          |> inline_aggregate_expressions(resource, parents)
          |> Enum.find_value(fn {value, target, stack} ->
            expression_diagnostic(source, value, target, stack, false)
          end)
        end

      _ ->
        nil
    end
  end

  defp cast_argument_range(
         source,
         %InvalidExpression{
           expression: %Ash.Query.Call{name: name, args: args},
           message: "Could not cast function arguments for " <> _
         },
         resource,
         parents
       ) do
    name = to_string(name)
    arity = length(args)

    calls =
      for entry <- [source | List.wrap(Map.get(source, :children))],
          {scopes, {{path, ^name}, ^arity, slots, operands}} <-
            Map.get(entry, :expression_argument_calls, []),
          do: {scopes, path, slots, operands}

    with [{scopes, path, slots, operands}] <- calls,
         [scope | ancestors] <-
           Enum.reduce(scopes, [resource | parents], &keyword_resource_scope/2),
         target when not is_nil(target) <- Info.related(scope, path),
         [_ | _] = signatures <- call_signatures(name, arity, target),
         context = {[target | ancestors], Map.get(source, :expression_arguments, [])},
         keyword_positions = MapSet.new(slots, &elem(&1, 0)),
         [{{line, column, last}, _}] <-
           positional_warnings(name, operands, signatures, keyword_positions, context) do
      %{line: line, column: column, end_column: last}
    else
      _ -> nil
    end
  end

  defp cast_argument_range(_source, _error, _resource, _parents), do: nil

  defp inline_aggregate_expressions(expression, resource, parents) do
    Ash.Filter.flat_map(expression, fn
      %Ash.Query.Ref{
        attribute: %Ash.Query.Aggregate{
          kind: :custom,
          agg_name: nil,
          name: name,
          query: %Ash.Query{resource: target},
          implementation: {_, options}
        },
        relationship_path: path
      }
      when is_binary(name) ->
        parent = if path == [], do: resource, else: Info.related(resource, path)
        stack = if parent, do: [parent | parents], else: parents
        for value <- expression_values(options), do: {value, target, stack}

      %Ash.Query.Exists{related?: false, resource: target, expr: body}
      when is_atom(target) and not is_nil(target) ->
        inline_aggregate_expressions(body, target, [resource | parents])

      %Ash.Query.Exists{related?: true, at_path: at_path, path: path, expr: body} ->
        if target = Info.related(resource, at_path ++ path) do
          inline_aggregate_expressions(body, target, [resource | parents])
        else
          []
        end

      %Ash.Query.Parent{expr: body} when parents != [] ->
        [parent | rest] = parents
        inline_aggregate_expressions(body, parent, rest)

      _ ->
        []
    end)
  end

  def argument_warnings(locations, generated_file) do
    entries = Enum.flat_map(locations, & &1.entries)
    by_line = Map.new(entries, &{&1.first, &1})
    children = Enum.group_by(entries, & &1.parent)

    {action_argument_warnings(locations, generated_file, by_line, children),
     calculation_argument_warnings(locations, generated_file, by_line, children)}
  end

  defp action_argument_warnings(locations, generated_file, by_line, children) do
    references =
      for %{expression_scope: {:resource, resource, _, _}} <- locations,
          action <- Info.actions(resource),
          arguments = MapSet.new(action.arguments, &Atom.to_string(&1.name)),
          entities =
            action_behavior_entities(action) ++
              global_action_behaviors(resource, action) ++
              guarded_pipeline_invocations(resource, action, by_line, generated_file),
          templates = action_templates(action, entities),
          source <-
            argument_reference_sources([action | entities], by_line, children, generated_file),
          {argument, location} <- argument_references(source, templates),
          uniq: true do
        {{argument, location}, {inspect(resource), action.name, arguments}}
      end

    for {{argument, location}, actions} <- Enum.group_by(references, &elem(&1, 0), &elem(&1, 1)),
        not Enum.any?(actions, fn {_, _, arguments} -> MapSet.member?(arguments, argument) end) do
      names = actions |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.sort()
      description = Enum.map_join(names, ", ", &inspect/1)

      warning =
        Map.merge(location, %{
          severity: :warning,
          message:
            "Undefined argument `#{argument}` in #{if length(names) == 1, do: "action", else: "actions"} #{description}."
        })

      {warning,
       Enum.map(actions, fn {resource, action, _} ->
         {resource, Atom.to_string(action), argument}
       end)}
    end
  end

  defp calculation_argument_warnings(locations, generated_file, by_line, children) do
    for %{expression_scope: {:resource, resource, _, _}} <- locations,
        %Calculation{calculation: {_, options}} = calculation <- Info.calculations(resource),
        arguments = MapSet.new(calculation.arguments, &Atom.to_string(&1.name)),
        source <- argument_reference_sources([calculation], by_line, children, generated_file),
        {argument, location} <- argument_references(source, options),
        not MapSet.member?(arguments, argument),
        uniq: true do
      Map.merge(location, %{
        severity: :warning,
        message: "Undefined argument `#{argument}` in calculation #{inspect(calculation.name)}."
      })
    end
  end

  defp action_behavior_entities(action) do
    action |> declared_action_behaviors() |> reachable_action_behaviors(action)
  end

  defp declared_action_behaviors(action) do
    Enum.flat_map(
      [:filters, :changes, :validations, :preparations, :emits],
      &Map.get(action, &1, [])
    )
  end

  defp global_action_behaviors(resource, action) do
    resource |> declared_global_behaviors(action) |> reachable_action_behaviors(action)
  end

  defp declared_global_behaviors(resource, action) do
    behaviors =
      case action.type do
        type when type in [:read, :action] -> Info.preparations(resource, type)
        type -> Info.changes(resource, type)
      end

    behaviors ++ global_action_validations(resource, action)
  end

  defp reachable_action_behaviors(behaviors, action) do
    Enum.filter(behaviors, &ActionGuards.possible?(Map.get(&1, :where), action.name))
  end

  defp action_templates(action, entities) do
    Map.take(action, [:filter, :upsert_condition, :manual, :run])
    |> Map.values()
    |> Kernel.++(
      Enum.flat_map(entities, fn entity ->
        [
          Map.get(entity, :filter),
          Map.get(entity, :values) | Keyword.values(behavior_options(entity))
        ]
      end)
    )
  end

  defp argument_references(source, templates) do
    for {argument, {spelling, {line, column}}} <- source.argument_reference_tokens,
        Ash.Expr.template_references?(templates, fn
          {:_arg, value} when is_atom(value) -> Atom.to_string(value) == argument
          {:_arg, value} -> value == argument
          _ -> false
        end) do
      {argument, Map.put(range(line, column, spelling), :file, source.file)}
    end
  end

  defp argument_reference_sources(entities, entries, children, generated_file) do
    for entity <- entities,
        source = expression_source(Entity.anno(entity), entries, generated_file),
        entry <- argument_source_subtree(source, children),
        uniq: true,
        do: entry
  end

  defp argument_source_subtree(nil, _children), do: []

  defp argument_source_subtree(source, children) do
    [
      source
      | Enum.flat_map(Map.get(children, source.scope, []), &argument_source_subtree(&1, children))
    ]
  end

  def validation_field_ranges(%Node{arguments: arguments, behavior_call_tokens: tokens} = node) do
    for {argument, index} <- Enum.with_index(arguments),
        {key, value} <- validation_field_slot(node.name, argument, index),
        {scope, value, path} <- validation_operand_scopes(key, value, [index]),
        {module, option, name, range} <- validation_call_field_ranges(value, tokens, path) do
      {scope, module, option, name, range}
    end
  end

  defp validation_field_slot("where", value, 0), do: [where: value]

  defp validation_field_slot(_, {:option, key, value}, _)
       when key in ["where", {:symbol, "where"}, {:string, "where"}],
       do: [where: value]

  defp validation_field_slot("validate", value, 0), do: [validation: value]
  defp validation_field_slot(_, _, _), do: []

  defp validation_operand_scopes(:where, {:list, values}, path),
    do: validation_operand_scopes(:where, values, path)

  defp validation_operand_scopes(:where, values, path) when is_list(values) do
    count = length(values)

    for {value, index} <- Enum.with_index(values),
        do: {{:where, index, count}, value, [index | path]}
  end

  defp validation_operand_scopes(:where, value, path), do: [{{:where, 0, 1}, value, path}]
  defp validation_operand_scopes(:validation, value, path), do: [{:validation, value, path}]

  defp validation_call_field_ranges({:call, helper, [value | _] = arguments}, tokens, path) do
    helper =
      helper
      |> String.replace_prefix("Elixir.", "")
      |> String.replace_prefix("Ash.Resource.Validation.Builtins.", "")

    cond do
      helper in ~w(all any negate) ->
        validation_call_field_ranges(value, tokens, [0 | path])

      helper in ~w(compare numericality) ->
        comparison_operand_ranges(value, arguments, tokens, path)

      true ->
        case Behaviors.validation_field_spec(helper) do
          {module, fields} ->
            for {{option, {_, shape}}, index} <- Enum.with_index(fields),
                {name, location} <-
                  validation_operand_ranges(Enum.at(arguments, index), tokens, path, index, shape),
                do: {module, option, name, location}

          nil ->
            []
        end
    end
  end

  defp validation_call_field_ranges({:list, values}, tokens, path),
    do: validation_call_field_ranges(values, tokens, path)

  defp validation_call_field_ranges(values, tokens, path) when is_list(values) do
    for {value, index} <- Enum.with_index(values),
        reference <- validation_call_field_ranges(value, tokens, [index | path]),
        do: reference
  end

  defp validation_call_field_ranges(_value, _tokens, _path), do: []

  defp comparison_operand_ranges(value, arguments, tokens, path) do
    subject =
      for {name, range} <- validation_operand_ranges(value, tokens, path, 0, :single),
          do: {Compare, :attribute, name, range}

    options = Map.new(Compare.comparison_options(), &{Atom.to_string(&1), &1})

    references =
      for {key, operand, option_path} <- comparison_options(arguments, path),
          option = options[key],
          {name, range} <- comparison_option_range(operand, tokens, option_path),
          do: {Compare, option, name, range}

    subject ++ references
  end

  defp comparison_options(arguments, path) do
    arguments
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {{:option, key, value}, index} ->
        key = if is_tuple(key), do: elem(key, 1), else: key
        [{key, value, [1, index | path]}]

      {{:list, options}, index} ->
        comparison_options(options, [index | path])

      _ ->
        []
    end)
  end

  defp comparison_option_range({:tuple, [{:symbol, "ref"}, value]}, tokens, path) do
    validation_operand_ranges(value, tokens, path, 1, :single)
  end

  defp comparison_option_range(value, tokens, [1 | path]) do
    for {:symbol, name} <- validation_field_values(value),
        range = tokens[[:value | path]],
        do: {name, range}
  end

  defp validation_operand_ranges(value, tokens, path, index, :list) do
    for {member, offset} <- Enum.with_index(validation_field_values(value)),
        {:symbol, name} <- validation_field_values(member),
        location =
          tokens[[{:argument, offset}, index | path]] || tokens[[{:argument, index} | path]],
        not is_nil(location),
        do: {name, location}
  end

  defp validation_operand_ranges(value, tokens, path, index, :single) do
    location = tokens[[{:argument, index} | path]]

    for {:symbol, name} <- validation_field_values(value),
        not is_nil(location),
        do: {name, location}
  end

  defp validation_field_values({:constant_expression, value}), do: validation_field_values(value)
  defp validation_field_values({:list, values}), do: values
  defp validation_field_values(value), do: List.wrap(value)

  def validation_field_warnings(locations, generated_file) do
    entries = Map.new(Enum.flat_map(locations, & &1.entries), &{&1.first, &1})

    references =
      for %{expression_scope: {:resource, resource, _, _}} <- locations,
          action <- Info.actions(resource),
          entity <- validation_field_entities(resource, action, entries, generated_file),
          {key, validations} <- action_validation_groups(entity),
          scopes = reachable_validation_fields(key, entity, validations, action.name),
          map_size(scopes) > 0,
          source = expression_source(option_annotation(entity, key), entries, generated_file),
          not is_nil(source),
          {scope, module, option, name, {line, column, end_column}} <-
            source.validation_field_ranges,
          fields = validation_scope_fields(key, scope, validations, scopes),
          {field, groups} <- List.wrap(fields[{module, option, name}]),
          uniq: true do
        groups =
          if groups == [:action_inputs], do: Behaviors.action_inputs(action.type), else: groups

        exists? = Enum.any?(groups, &validation_field_exists?(&1, resource, action, field))
        kind = Enum.map_join(groups, " or ", &validation_field_kind/1)

        location = %{file: source.file, line: line, column: column, end_column: end_column}
        {{module, field, kind, location}, {action.name, exists?}}
      end

    for {{module, field, kind, location}, actions} <-
          Enum.group_by(references, &elem(&1, 0), &elem(&1, 1)),
        actions = missing_validation_actions(module, actions),
        actions != [] do
      names = actions |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()
      description = Enum.map_join(names, ", ", &inspect/1)
      scope = if length(names) == 1, do: "action", else: "actions"

      Map.merge(location, %{
        severity: :warning,
        message: "Unknown #{kind} #{inspect(field)} in #{scope} #{description}."
      })
    end
  end

  defp reachable_validation_fields(:validation, entity, validations, action) do
    if ActionGuards.possible?(entity.where, action),
      do: %{validation: Map.new(validated_fields(validations))},
      else: %{}
  end

  defp reachable_validation_fields(:where, _entity, validations, action) do
    validations
    |> ActionGuards.reachable_conditions(action)
    |> Stream.with_index()
    |> Map.new(fn {validation, index} -> {index, Map.new(validated_fields(validation))} end)
  end

  defp validation_scope_fields(:validation, :validation, _validations, scopes),
    do: Map.get(scopes, :validation, %{})

  defp validation_scope_fields(:where, {:where, index, count}, validations, scopes) do
    # A pipeline's invocation guards run before its own authored guard list.
    Map.get(scopes, length(List.wrap(validations)) - count + index, %{})
  end

  defp validation_scope_fields(_key, _scope, _validations, _scopes), do: %{}

  defp missing_validation_actions(module, actions)
       when module in [
              Compare,
              Validation.ArgumentEquals,
              Validation.ArgumentDoesNotEqual,
              Validation.ArgumentIn
            ],
       do: Enum.reject(actions, &elem(&1, 1))

  defp missing_validation_actions(_module, actions) do
    if Enum.any?(actions, &elem(&1, 1)), do: [], else: actions
  end

  defp validation_field_exists?(:attributes, resource, _action, field),
    do: not is_nil(Info.attribute(resource, field))

  defp validation_field_exists?(:relationships, resource, _action, field),
    do: not is_nil(Info.relationship(resource, field))

  defp validation_field_exists?(:arguments, _resource, action, field),
    do: Enum.any?(action.arguments, &(&1.name == field))

  defp validation_field_kind(:attributes), do: "attribute"
  defp validation_field_kind(:relationships), do: "relationship"
  defp validation_field_kind(:arguments), do: "argument"

  defp validated_fields(validations) do
    Enum.flat_map(List.wrap(validations), fn
      {module, options} when module in [Validation.All, Validation.Any] ->
        validated_fields(options[:validations])

      {Validation.Negate, options} ->
        validated_fields(options[:validation])

      {Compare, options} ->
        for {key, value} <- Keyword.take(options, [:attribute | Compare.comparison_options()]),
            field = if(key == :attribute, do: value, else: Compare.reference_operand(value)),
            is_atom(field) and not is_nil(field),
            do: {{Compare, key, Atom.to_string(field)}, {field, [:action_inputs]}}

      {module, options} ->
        for {key, {groups, _}} <- Behaviors.validation_field_options(module),
            field <- List.wrap(options[key]),
            is_atom(field) and not is_nil(field),
            do: {{module, key, Atom.to_string(field)}, {field, groups}}

      _ ->
        []
    end)
  end

  defp validation_field_entities(resource, action, entries, generated_file) do
    declared_action_behaviors(action) ++
      declared_global_behaviors(resource, action) ++
      pipeline_invocations(resource, action, entries, generated_file)
  end

  defp guarded_pipeline_invocations(resource, action, entries, generated_file) do
    resource
    |> pipeline_invocations(action, entries, generated_file)
    |> reachable_action_behaviors(action)
  end

  defp pipeline_invocations(resource, action, entries, generated_file) do
    with %{scope: scope} <- expression_source(Entity.anno(action), entries, generated_file) do
      for reference <- Spark.Dsl.Extension.get_persisted(resource, :pipe_through_guards, []),
          %{parent: ^scope} <- [
            expression_source(Entity.anno(reference), entries, generated_file)
          ],
          do: reference
    else
      _ -> []
    end
  end

  defp global_action_validations(_resource, %{skip_global_validations?: true}), do: []
  defp global_action_validations(resource, action), do: Info.validations(resource, action.type)

  def validation_action_warnings(locations, generated_file) do
    entries = Map.new(Enum.flat_map(locations, & &1.entries), &{&1.first, &1})

    references =
      for %{expression_scope: {:resource, resource, _, _}} <- locations,
          entity <- behavior_entities(resource),
          {key, validations} <- action_validation_groups(entity),
          action <- validation_actions(validations),
          annotation = Entity.property_anno(entity, key) || Entity.anno(entity),
          source = expression_source(annotation, entries, generated_file),
          not is_nil(source),
          {":" <> _ = token, {line, column} = position} <- source.validation_action_tokens,
          Parser.symbol!(token, source.file, position) == {:symbol, Atom.to_string(action)},
          uniq: true do
        location = Map.put(range(line, column, token), :file, source.file)
        {{action, location}, resource}
      end

    # A shared fragment can guard a validation for an action only some resources define.
    for {{action, location}, resources} <-
          Enum.group_by(references, &elem(&1, 0), &elem(&1, 1)),
        not Enum.any?(resources, &Info.action(&1, action)) do
      Map.merge(location, %{
        severity: :warning,
        message: "action_is: no action #{inspect(action)} on the resource using this check"
      })
    end
  end

  defp action_validation_groups(%Validation{validation: validation, where: where}),
    do: [validation: [validation], where: where]

  defp action_validation_groups(entity), do: [where: Map.get(entity, :where, [])]

  defp validation_actions(validations) do
    Enum.flat_map(List.wrap(validations), fn
      {Validation.ActionIs, options} ->
        List.wrap(options[:action])

      {module, options} when module in [Validation.Any, Validation.All] ->
        validation_actions(options[:validations])

      {Validation.Negate, options} ->
        validation_actions(options[:validation])

      _ ->
        []
    end)
  end

  def sort_errors(locations, generated_file) do
    entries = Map.new(Enum.flat_map(locations, & &1.entries), &{&1.first, &1})

    for %{expression_scope: {:resource, resource, _, _}} <- locations,
        {annotation, target, key, sort, occurrence} <- resource_sorts(resource),
        not is_nil(target) and sort not in [nil, []] and not runtime_template?(sort),
        source = build_option_source(annotation, entries, generated_file, key, occurrence),
        {:error, error} <- [validate_sort(target, key, sort)],
        sort_error?(error),
        uniq: true do
      range =
        query_option_error_range(source, key, error) ||
          Map.take(source, [:line, :column, :end_column])

      Map.merge(range, %{file: source.file, severity: :error, message: Exception.message(error)})
    end
  end

  def load_errors(locations, generated_file) do
    entries = Map.new(Enum.flat_map(locations, & &1.entries), &{&1.first, &1})

    for %{expression_scope: {:resource, resource, _, _}} <- locations,
        {annotation, key, load, occurrence} <- resource_loads(resource),
        load not in [nil, []],
        source = build_option_source(annotation, entries, generated_file, key, occurrence),
        error <- load_statement_errors(resource, load),
        uniq: true do
      range =
        query_option_error_range(source, key, error) ||
          Map.take(source, [:line, :column, :end_column])

      Map.merge(range, %{file: source.file, severity: :error, message: Exception.message(error)})
    end
  end

  def concat_errors(locations, generated_file) do
    entries = Map.new(Enum.flat_map(locations, & &1.entries), &{&1.first, &1})

    for %{expression_scope: {:resource, resource, _, _}} <- locations,
        {annotation, calculation} <- concat_calculations(resource),
        source = expression_source(annotation, entries, generated_file),
        diagnostic <- concat_field_errors(resource, calculation, source),
        uniq: true,
        do: diagnostic
  end

  defp concat_calculations(resource) do
    declared =
      for %Calculation{calculation: {Calculation.Concat, _} = calculation} = entity <-
            Info.calculations(resource),
          do: {option_annotation(entity, :calculation), calculation}

    prepared =
      for {annotation, :calculate, value, _occurrence} <- build_options(resource),
          calculation = query_calculation(value),
          do: {annotation, calculation}

    declared ++ prepared
  end

  defp query_calculation(calculation)
       when is_tuple(calculation) and tuple_size(calculation) in [3, 4],
       do: elem(calculation, 2)

  defp query_calculation(_calculation), do: nil

  defp concat_field_errors(
         resource,
         {Calculation.Concat, options},
         %{concat_argument_tokens: tokens} = source
       )
       when tokens != [] do
    missing =
      for key <- List.wrap(options[:keys]),
          is_atom(key),
          is_nil(Info.field(resource, key)),
          into: %{},
          do: {Atom.to_string(key), key}

    matches =
      for {":" <> _ = spelling, {line, column} = position} <- tokens,
          {:symbol, key} = Parser.symbol!(spelling, source.file, position),
          {:ok, field} <- [Map.fetch(missing, key)],
          do: {field, range(line, column, spelling)}

    matches =
      case {map_size(missing), matches, tokens} do
        {size, [], [{"@" <> _ = spelling, {line, column}}]} when size > 0 ->
          Enum.map(Map.values(missing), &{&1, range(line, column, spelling)})

        _ ->
          matches
      end

    for {key, location} <- matches do
      Map.merge(location, %{
        file: source.file,
        severity: :error,
        message: "Unknown field #{inspect(key)} in concat."
      })
    end
  end

  defp concat_field_errors(_resource, _calculation, _source), do: []

  def selection_diagnostics(locations, generated_file) do
    entries = Map.new(Enum.flat_map(locations, & &1.entries), &{&1.first, &1})

    for %{expression_scope: {:resource, resource, _, _}} <- locations,
        {annotation, key, fields, occurrence} <- resource_selections(resource),
        not runtime_template?(fields),
        source = build_option_source(annotation, entries, generated_file, key, occurrence),
        diagnostic <- query_option_diagnostics(resource, key, fields, source),
        uniq: true,
        do: diagnostic
  end

  def interface_query_errors(locations, generated_file) do
    entries = Map.new(Enum.flat_map(locations, & &1.entries), &{&1.first, &1})

    for owner <- locations,
        {resource, %Ash.Resource.Interface{default_options: defaults} = interface} <-
          default_interfaces(owner),
        Keyword.keyword?(defaults) and defaults != [],
        %{type: type} <- List.wrap(Info.action(resource, interface.action || interface.name)),
        schema = Ash.Resource.Interface.default_option_schema(type, interface),
        source =
          expression_source(
            option_annotation(interface, :default_options),
            entries,
            generated_file
          ),
        not is_nil(source),
        {{path, value}, occurrence} <-
          defaults
          |> Keyword.take(Keyword.keys(schema))
          |> interface_query_values()
          |> with_occurrences(&elem(&1, 0)),
        not runtime_template?(value),
        scoped = interface_query_source(source, path, occurrence),
        key = List.last(path),
        diagnostic <-
          query_option_diagnostics(resource, key, value, scoped) ++
            interface_sort_expression_diagnostics(resource, key, value, scoped),
        uniq: true,
        do: diagnostic
  end

  defp interface_sort_expression_diagnostics(resource, key, value, source)
       when key in @sort_options do
    for sort <- List.wrap(value),
        %Ash.Query.Calculation{module: Calculation.Expression, opts: options} <-
          [sort_expression_calculation(sort)],
        diagnostic <- check_authored_expression(source, options[:expr], resource),
        do: diagnostic
  end

  defp interface_sort_expression_diagnostics(_resource, _key, _value, _source), do: []

  defp sort_expression_calculation({calculation, _order}), do: calculation
  defp sort_expression_calculation(calculation), do: calculation

  defp default_interfaces(%{
         definition: "resource",
         expression_scope: {:resource, resource, _, _}
       }) do
    Enum.map(Info.interfaces(resource), &{resource, &1})
  end

  defp default_interfaces(%{definition: "domain", module: name}) do
    case Aliases.compiled_module(name) do
      nil ->
        []

      domain ->
        for reference <- Ash.Domain.Info.resource_references(domain),
            interface <- reference.definitions,
            do: {reference.resource, interface}
    end
  end

  defp default_interfaces(_owner), do: []

  defp interface_query_values(defaults) do
    loads = for {:load, value} <- defaults, do: {[:load], value}

    nested =
      for key <- [:query, :page, :bulk_options, :stream_options],
          {^key, values} <- defaults,
          is_list(values),
          {option, value} <- values,
          interface_query_option?(key, option),
          do: {[key, option], value}

    loads ++ nested
  end

  defp interface_query_option?(:query, option) do
    option in @selection_options or
      option in [
        :sort,
        :sort_input,
        :default_sort,
        :distinct_sort,
        :distinct,
        :load,
        :strict_load,
        :filter,
        :filter_input,
        :calculate,
        :aggregate
      ]
  end

  defp interface_query_option?(:page, option), do: option == :filter
  defp interface_query_option?(_group, option), do: option == :load

  defp query_option_diagnostics(resource, :aggregate, value, source) do
    for {expression, target, parents} <-
          query_option_expressions({:aggregate, value}, resource, []),
        diagnostic <- check_authored_expression(source, expression, target, parents),
        do: diagnostic
  end

  defp query_option_diagnostics(resource, key, value, source)
       when key in [:filter, :filter_input] do
    List.wrap(expression_diagnostic(source, filter_statement(value, key), resource, [], true))
  end

  defp query_option_diagnostics(resource, :calculate, value, source) do
    calculation = query_calculation(value)

    expression_diagnostics =
      calculation
      |> expression_values()
      |> Enum.flat_map(&check_authored_expression(source, &1, resource))

    concat_field_errors(resource, calculation, source) ++ expression_diagnostics
  end

  defp query_option_diagnostics(resource, key, value, source) do
    fallback = Map.take(source, [:line, :column, :end_column])

    for error <- query_option_errors(resource, key, value) do
      {range, message} =
        case error do
          %NoSuchAttribute{attribute: field} when not (is_atom(field) or is_binary(field)) ->
            {fallback, "Expected an attribute name in #{key}, got: #{inspect(field)}."}

          %NoSuchAttribute{attribute: field} when key == :deselect ->
            {query_option_error_range(source, key, error) || fallback,
             "Unknown attribute #{inspect(field)} in deselect."}

          _ ->
            {query_option_error_range(source, key, error) || fallback, Exception.message(error)}
        end

      severity = if key == :deselect, do: :warning, else: :error
      Map.merge(range, %{file: source.file, severity: severity, message: message})
    end
  end

  defp query_option_errors(resource, key, value)
       when key in @sort_options do
    for {:error, error} <- [validate_sort(resource, key, value)],
        sort_error?(error),
        do: error
  end

  defp query_option_errors(resource, key, value) when key in [:load, :strict_load],
    do: load_statement_errors(resource, value)

  defp query_option_errors(resource, key, fields) do
    fields = if key == :deselect, do: List.wrap(fields), else: fields
    Enum.filter(Ash.Query.select(resource, fields).errors, &is_struct(&1, NoSuchAttribute))
  end

  defp interface_query_source(source, path, occurrence),
    do:
      query_option_source(
        source,
        ["default_options" | Enum.map(path, &Atom.to_string/1)],
        occurrence
      )

  defp build_option_source(annotation, entries, generated_file, key, occurrence) do
    if source = expression_source(annotation, entries, generated_file) do
      query_option_source(source, ["build", Atom.to_string(key)], occurrence)
    end
  end

  defp query_option_source(source, path, occurrence) do
    locations =
      Enum.map(source.constraint_locations, fn {key, parents, line, column, end_column} ->
        {Enum.map(parents, &elem(&1, 0)) ++ [key], {line, column}, end_column}
      end)

    matching = Enum.filter(locations, &(elem(&1, 0) == path))

    with {^path, {line, column} = start, end_column} <- Enum.at(matching, occurrence) do
      boundaries =
        for {keys, position, _} <- locations,
            keys == path or not List.starts_with?(keys, path),
            do: position

      outer_options = for {_, line, column, _} <- source.option_locations, do: {line, column}

      finish =
        (boundaries ++ outer_options)
        |> Enum.filter(&(&1 > start))
        |> Enum.min(fn -> nil end)

      scoped = %{source | line: line, column: column, end_column: end_column}

      Enum.reduce(
        [
          :expression_reference_tokens,
          :expression_call_tokens,
          :expression_input_tokens,
          :concat_argument_tokens,
          :sort_input_string_tokens
        ],
        scoped,
        fn key, scoped ->
          selected =
            Enum.filter(tokens(source, key), fn token ->
              option_position?(option_token_position(token, key), start, finish)
            end)

          Map.put(scoped, key, selected)
        end
      )
      |> Map.put(:expression_argument_calls, option_argument_calls(source, start, finish))
      |> Map.put(:children, [])
    else
      _ -> source
    end
  end

  defp option_argument_calls(source, start, finish) do
    for {_scope, {_target, _arity, slots, operands}} = call <-
          Map.get(source, :expression_argument_calls, []),
        argument_call_in_option?(slots, operands, start, finish),
        do: call
  end

  defp argument_call_in_option?(slots, operands, start, finish) do
    Enum.any?(operands, fn
      {_value, {line, column, _}} -> option_position?({line, column}, start, finish)
      {_value, nil} -> false
    end) or
      Enum.any?(slots, fn {_index, options} ->
        Enum.any?(options, fn {_key, {line, column, _}, _value, _range} ->
          option_position?({line, column}, start, finish)
        end)
      end)
  end

  defp option_position?(position, start, finish),
    do: position > start and (is_nil(finish) or position < finish)

  defp with_occurrences(entries, key) do
    {indexed, _counts} =
      Enum.map_reduce(entries, %{}, fn entry, counts ->
        {occurrence, counts} =
          Map.get_and_update(counts, key.(entry), fn count ->
            count = count || 0
            {count, count + 1}
          end)

        {{entry, occurrence}, counts}
      end)

    indexed
  end

  defp option_token_position({_, {_, position}, _}, :expression_input_tokens), do: position
  defp option_token_position({_, {_, position, _}, _}, :expression_input_tokens), do: position
  defp option_token_position(token, _key), do: elem(token, 1)

  defp resource_selections(resource) do
    write_selections = change_targets(resource, Change.Select)

    selections =
      Enum.filter(build_options(resource), fn {_, key, _, _} -> key in @selection_options end)

    selections ++ write_selections
  end

  defp resource_loads(resource) do
    preparations =
      for {_, key, _, _} = option <- build_options(resource),
          key in [:load, :strict_load],
          do: option

    calculations =
      for %Calculation{calculation: {implementation, _}} = calculation <-
            Info.calculations(resource),
          implementation != Calculation.Expression do
        {option_annotation(calculation, :load), :load, calculation.load, 0}
      end

    publications =
      for publication <- Ash.Notifier.PubSub.Info.publications(resource) do
        {option_annotation(publication, :load), :load, publication.load, 0}
      end

    preparations ++ calculations ++ publications ++ change_targets(resource, Change.Load)
  end

  defp change_targets(resource, module) do
    for %Change{change: {^module, options}} = change <- behavior_entities(resource) do
      key =
        case module do
          Change.Load -> :load
          Change.Select -> if options[:ensure?], do: :ensure_selected, else: :select
        end

      {option_annotation(change, :change), key, options[:target], 0}
    end
  end

  defp load_statement_errors(resource, statement) do
    if Info.resource?(resource) && !runtime_template?(statement) do
      Enum.flat_map(List.wrap(statement), &load_entry_errors(resource, &1))
    else
      []
    end
  end

  defp load_entry_errors(resource, {field, %Ash.Query{}}) when is_atom(field) do
    if Info.relationship(resource, field), do: [], else: [InvalidLoad.exception(load: field)]
  end

  defp load_entry_errors(resource, {field, {arguments, through}}) when is_atom(field) do
    case Info.calculation(resource, field) do
      %Calculation{} = calculation ->
        case validate_load_inputs(calculation, arguments) do
          [] -> load_through_errors(calculation, through)
          errors -> errors
        end

      nil ->
        [InvalidLoad.exception(load: field)]
    end
  end

  defp load_entry_errors(resource, {field, nested}) when is_atom(field) do
    cond do
      relationship = Info.relationship(resource, field) ->
        load_statement_errors(relationship.destination, nested)

      calculation = Info.calculation(resource, field) ->
        validate_load_inputs(calculation, nested)

      attribute = Info.attribute(resource, field) ->
        load_through_errors(attribute, nested)

      true ->
        [InvalidLoad.exception(load: field)]
    end
  end

  defp load_entry_errors(resource, field) when is_atom(field) and not is_nil(field) do
    case Info.field(resource, field) do
      %Calculation{} = calculation -> validate_load_inputs(calculation, %{})
      nil -> [InvalidLoad.exception(load: field)]
      _ -> []
    end
  end

  defp load_entry_errors(_resource, _value), do: []

  defp load_through_errors(_field, nil), do: []

  defp load_through_errors(field, nested) do
    if is_struct(field, Calculation) or Ash.Type.can_load?(field.type, field.constraints) do
      type_load_errors(field.type, field.constraints, nested)
    else
      [InvalidLoad.exception(load: field.name)]
    end
  end

  defp type_load_errors(type, constraints, nested) do
    cond do
      embedded = Types.embedded_resource(type) ->
        load_statement_errors(embedded, nested)

      members = Types.union_members(type, constraints) ->
        union_load_errors(members, nested)

      true ->
        []
    end
  end

  defp union_load_errors(members, loads) when is_list(loads) or is_map(loads) do
    Enum.flat_map(loads, fn
      {:*, nested} ->
        wildcard_load_errors(members, nested)

      {member, nested} when is_atom(member) ->
        case Map.fetch(members, Atom.to_string(member)) do
          {:ok, %{type: type, constraints: constraints}} ->
            type_load_errors(type, constraints, nested)

          :error ->
            [InvalidLoad.exception(load: member)]
        end

      invalid ->
        [InvalidLoad.exception(load: invalid)]
    end)
  end

  defp union_load_errors(_members, load), do: [InvalidLoad.exception(load: load)]

  defp wildcard_load_errors(members, nested) do
    # Wildcard loads are applied to the variants present at runtime. Only report
    # errors that hold for every inspectable target, and defer to opaque types.
    targets =
      Enum.map(members, fn {_name, %{type: type, constraints: constraints}} ->
        cond do
          resource = Types.embedded_resource(type) -> resource
          Ash.Type.can_load?(type, constraints || []) -> :opaque
          true -> nil
        end
      end)

    case targets |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        []

      [first | rest] = resources ->
        if :opaque in resources do
          []
        else
          alternatives =
            Enum.map(
              rest,
              &MapSet.new(load_statement_errors(&1, nested), fn error ->
                Exception.message(error)
              end)
            )

          Enum.filter(load_statement_errors(first, nested), fn error ->
            message = Exception.message(error)
            Enum.all?(alternatives, &MapSet.member?(&1, message))
          end)
        end
    end
  end

  defp validate_load_inputs(calculation, arguments) do
    if Keyword.keyword?(arguments) || (is_map(arguments) && !is_struct(arguments)) do
      calculation = %{calculation | arguments: Enum.map(calculation.arguments, &static_default/1)}

      case Ash.Query.validate_calculation_arguments(calculation, arguments) do
        {:error, error} -> if editor_error?(error), do: [error], else: []
        {:ok, _} -> []
      end
    else
      [InvalidLoad.exception(load: calculation.name)]
    end
  rescue
    # User-defined Ash types can require runtime context to validate an input.
    _error -> []
  end

  # The native validator only checks whether a default was provided. Keep that
  # fact without calling an omitted argument's runtime default.
  defp static_default(%{default: default} = argument)
       when is_function(default, 0) or (is_tuple(default) and tuple_size(default) == 3),
       do: %{argument | default: :spark_runtime_default}

  defp static_default(argument), do: argument

  defp resource_sorts(resource) do
    relationships =
      for relationship <- Info.relationships(resource), key <- [:sort, :default_sort] do
        {option_annotation(relationship, key), relationship.destination, key,
         Map.get(relationship, key), 0}
      end

    aggregates =
      for aggregate <- Info.aggregates(resource) do
        target = aggregate.resource || Info.related(resource, aggregate.relationship_path)
        {option_annotation(aggregate, :sort), target, :sort, aggregate.sort, 0}
      end

    pagination =
      for %Read{pagination: %Read.Pagination{} = pagination} <- Info.actions(resource) do
        {option_annotation(pagination, :stable_sort), resource, :stable_sort,
         pagination.stable_sort, 0}
      end

    preparations =
      for {annotation, key, sort, occurrence} <- build_options(resource),
          key in [:sort, :sort_input, :default_sort, :distinct_sort, :distinct],
          do: {annotation, resource, key, sort, occurrence}

    relationships ++ aggregates ++ pagination ++ preparations
  end

  defp build_options(resource) do
    for %Preparation{preparation: {Build, options}} = preparation <- behavior_entities(resource),
        {{key, value}, occurrence} <- indexed_build_options(options),
        do: {option_annotation(preparation, :preparation), key, value, occurrence}
  end

  defp indexed_build_options(options) do
    # A pipeline preparation also appears on each action that uses it.
    entries = for {_, _} = option <- List.wrap(options[:options]), do: option
    with_occurrences(entries, &elem(&1, 0))
  end

  defp option_annotation(entity, key),
    do: Entity.property_anno(entity, key) || Entity.anno(entity)

  defp validate_sort(resource, key, sort) do
    if key == :sort_input,
      do: Ash.Sort.parse_input(resource, sort),
      else: Ash.Actions.Sort.process(resource, sort)
  rescue
    # Custom sort calculations can require application query context.
    _error -> :unknown
  end

  defp sort_error?(%type{}) when type in [InvalidSortOrder, UnsortableField], do: true
  defp sort_error?(error), do: editor_error?(error)

  defp query_option_error_range(source, key, error) do
    tokens = tokens(source, :expression_reference_tokens)
    spelling = Atom.to_string(key)

    option_tokens =
      case Enum.split_while(tokens, &(elem(&1, 0) != spelling)) do
        {_, [_option | rest]} -> rest
        {_, []} -> tokens
      end

    case error do
      %NoSuchInput{input: input, calculation: name} ->
        unique_option_token(source, option_tokens, input) ||
          unique_option_token(source, option_tokens, name)

      %InvalidCalculationArgument{field: field, calculation: name} ->
        unique_option_token(source, option_tokens, field) ||
          unique_option_token(source, option_tokens, name)

      %type{field: field} when key == :sort_input and type in [NoSuchField, UnsortableField] ->
        sort_input_field_range(source, option_tokens, field)

      %type{field: field} when type in [NoSuchField, UnsortableField] ->
        unique_option_token(source, option_tokens, field)

      %NoSuchAttribute{attribute: attribute} ->
        unique_option_token(source, option_tokens, attribute)

      %InvalidLoad{load: field} when is_atom(field) ->
        unique_option_token(source, option_tokens, field)

      %InvalidSortOrder{order: order} when is_atom(order) or is_binary(order) ->
        unique_option_token(source, option_tokens, order)

      _ ->
        nil
    end
  end

  defp sort_input_field_range(source, option_tokens, field)
       when is_atom(field) or is_binary(field) do
    field = to_string(field)

    strings =
      for {spelling, {line, column} = position} <- tokens(source, :sort_input_string_tokens),
          {decoded, offsets} <-
            List.wrap(Literal.quoted_string_offsets(spelling, source.file, position)),
          {left, right} <- sort_string_fields(decoded, field),
          {:ok, first} <- [Map.fetch(offsets, left)],
          {:ok, last} <- [Map.fetch(offsets, right)] do
        %{line: line, column: column + first, end_column: column + last}
      end

    case {unique_option_token(source, option_tokens, field), Enum.uniq(strings)} do
      {nil, [string]} -> string
      {reference, []} -> reference
      _ -> nil
    end
  end

  defp sort_input_field_range(_source, _option_tokens, _field), do: nil

  defp sort_string_fields(decoded, field) do
    # A binary sort input is comma-separated. A string inside a list can itself
    # be a field name containing a comma.
    entries =
      if String.contains?(field, ","),
        do: [[{0, byte_size(decoded)}]],
        else: Regex.scan(~r/[^,]+/u, decoded, return: :index)

    for [{start, length}] <- entries,
        entry = binary_part(decoded, start, length),
        prefix = byte_size(Enum.at(Regex.run(~r/^(?:\+\+|--|[+-])/, entry) || [], 0, "")),
        path = binary_part(entry, prefix, length - prefix),
        [{offset, size}] <- Regex.scan(~r/[^.]+/u, path, return: :index),
        binary_part(path, offset, size) == field,
        first = start + prefix + offset,
        do: {first, first + size}
  end

  defp unique_option_token(source, tokens, name) do
    name = to_string(name)

    matches =
      for {spelling, position} <- tokens,
          key = input_key(spelling, position, source.file),
          key == name or String.ends_with?(key, "." <> name),
          do: {spelling, position}

    case matches do
      [{spelling, {line, column}}] -> range(line, column, spelling)
      _ -> nil
    end
  end

  defp editor_error?(%type{})
       when type in [MissingAggregateReadArguments, NoReadAction, NoSuchResource],
       do: true

  defp editor_error?(%NoSuchAction{type: :read}), do: true

  defp editor_error?(%NoSuchInput{calculation: name}), do: is_atom(name) and not is_nil(name)

  defp editor_error?(%InvalidCalculationArgument{value: value}) do
    # Ash fills runtime inputs before validating calculation arguments. A
    # captured template can become a literal even when allow_expr? is false.
    not runtime_template?(value)
  end

  defp editor_error?(%InvalidExpression{expression: %Ash.Query.Call{}}), do: true

  defp editor_error?(%type{})
       when type in [
              NoSuchFunction,
              NoSuchField,
              NoSuchRelationship,
              NoSuchFilterPredicate,
              InvalidFilterReference
            ],
       do: true

  defp editor_error?(_error), do: false

  defp runtime_template?(value) do
    Ash.Expr.template_references?(value, fn
      {tag, _} when tag in [:_actor, :_arg, :_context, :_atomic_ref] -> true
      :_tenant -> true
      _ -> false
    end)
  end

  def expression_source(nil, _entries, _generated_file), do: nil

  def expression_source(annotation, entries, generated_file) do
    if to_string(:erl_anno.file(annotation)) == generated_file do
      Map.get(entries, :erl_anno.line(annotation))
    end
  end

  defp behavior_entities(resource), do: Enum.map(behavior_entity_contexts(resource), &elem(&1, 0))

  defp behavior_expression_contexts(resource, entries, generated_file) do
    scoped =
      for action <- Info.actions(resource),
          entity <-
            global_action_behaviors(resource, action) ++
              guarded_pipeline_invocations(resource, action, entries, generated_file),
          action.arguments != [],
          do: {entity, action.arguments}

    Enum.uniq(behavior_entity_contexts(resource) ++ scoped)
  end

  defp behavior_entity_contexts(resource) do
    global =
      Info.changes(resource) ++
        Info.validations(resource) ++
        Info.calculations(resource) ++
        Info.relationships(resource) ++
        Info.aggregates(resource) ++
        Spark.Dsl.Extension.get_entities(resource, [:preparations])

    scoped =
      for owner <- Info.actions(resource) ++ Info.pipelines(resource),
          entity <- [
            owner
            | Enum.flat_map(
                [:changes, :validations, :preparations, :emits],
                &Map.get(owner, &1, [])
              )
          ],
          do: {entity, behavior_context_arguments(owner, entity)}

    guarded_pipelines = Spark.Dsl.Extension.get_persisted(resource, :pipe_through_guards, [])

    Enum.map(global, &{&1, Map.get(&1, :arguments, [])}) ++
      scoped ++ Enum.map(guarded_pipelines, &{&1, []})
  end

  defp behavior_context_arguments(%{arguments: arguments, name: action}, entity) do
    # Preserve structural diagnostics for unreachable steps. Only attach the
    # action's input types when the action can reach the step.
    if ActionGuards.possible?(Map.get(entity, :where), action), do: arguments, else: []
  end

  defp behavior_context_arguments(_owner, _entity), do: []

  defp behavior_options(%Change{change: {_, options}, where: where}),
    do: [change: options, where: where]

  defp behavior_options(%Validation{opts: options, where: where}),
    do: [validation: options, where: where]

  defp behavior_options(%Preparation{preparation: {_, options}, where: where}),
    do: [preparation: options, where: where]

  defp behavior_options(%Calculation{calculation: {implementation, options}})
       when implementation != Calculation.Expression,
       do: [calculation: options]

  defp behavior_options(%Action{run: {_, options}}), do: [run: options]

  defp behavior_options(%kind{manual: {_, options}}) when kind in [Create, Read, Update, Destroy],
    do: [manual: options]

  defp behavior_options(%kind{where: where}) when kind in [Emit, PipeThrough], do: [where: where]
  defp behavior_options(_entity), do: []

  defp behavior_expressions(%Change{change: {Change.Filter, options}, where: where}, resource) do
    [
      {:change, filter_statement(options[:filter]), resource, []}
      | Enum.map(expression_values(where), &{:where, &1, resource, []})
    ]
  end

  defp behavior_expressions(%Preparation{preparation: {Build, options}, where: where}, resource) do
    preparation =
      for {{key, _} = option, occurrence} <- indexed_build_options(options),
          {expression, target, parents} <- query_option_expressions(option, resource, []),
          do: {{:build, key, occurrence}, expression, target, parents}

    preparation ++ Enum.map(expression_values(where), &{:where, &1, resource, []})
  end

  defp behavior_expressions(%{manual: {_, options}, destination: destination}, resource) do
    for expression <- expression_values(options) do
      {:manual, expression, destination, [resource]}
    end
  end

  defp behavior_expressions(%Aggregate{implementation: implementation} = aggregate, resource) do
    target = aggregate.resource || Info.related(resource, aggregate.relationship_path)

    for {expression, target, parents} <-
          aggregate_implementation_expressions(implementation, target, resource) do
      {:implementation, expression, target, parents}
    end
  end

  defp behavior_expressions(entity, resource) do
    for {key, options} <- behavior_options(entity),
        expression <- expression_values(options),
        do: {key, expression, resource, []}
  end

  defp query_expressions(options, resource, parents) when is_list(options),
    do: Enum.flat_map(options, &query_option_expressions(&1, resource, parents))

  defp query_expressions(_options, _resource, _parents), do: []

  defp query_option_expressions({:aggregate, {_, _, target, options}}, resource, _parents)
       when is_list(options),
       do: aggregate_query_expressions(target, options, resource)

  defp query_option_expressions({key, value}, resource, parents)
       when key in [:filter, :filter_input],
       do: [{filter_statement(value, key), resource, parents}]

  defp query_option_expressions(option, resource, parents),
    do: Enum.map(expression_values(option), &{&1, resource, parents})

  defp aggregate_query_expressions(target, options, resource) do
    related =
      case List.wrap(target) do
        [module] when is_atom(module) ->
          if Info.resource?(module), do: module, else: Info.related(resource, [module])

        path ->
          Info.related(resource, path)
      end

    query = if related, do: query_expressions(options[:query], related, [resource]), else: []

    query ++
      aggregate_implementation_expressions(options[:implementation], related, resource) ++
      aggregate_join_expressions(options[:join_filters], resource)
  end

  defp aggregate_implementation_expressions({_, options}, target, parent)
       when not is_nil(target) do
    for expression <- expression_values(options), do: {expression, target, [parent]}
  end

  defp aggregate_implementation_expressions(_, _target, _parent), do: []

  defp aggregate_join_expressions(filters, resource) when is_map(filters) or is_list(filters) do
    for {path, filter} <- filters,
        [target | parents] <- [join_filter_scope(resource, List.wrap(path))],
        not is_nil(filter),
        do: {filter_statement(filter), target, parents}
  end

  defp aggregate_join_expressions(_filters, _resource), do: []

  def expression_values(values) when is_list(values),
    do: Enum.flat_map(values, &expression_values/1)

  def expression_values(values) when is_map(values) and not is_struct(values),
    do: values |> Map.to_list() |> expression_values()

  def expression_values({:_atomic_ref, _} = template), do: [template]

  def expression_values(values) when is_tuple(values),
    do: values |> Tuple.to_list() |> expression_values()

  def expression_values(value) do
    if Ash.Expr.expr?(value), do: [value], else: []
  end

  defp sourced_nodes(resource, nodes, attachments, fragments) do
    Enum.map(nodes, &{&1, resource}) ++
      Enum.flat_map(attachments, fn fragment ->
        Enum.map(Map.get(fragments, fragment, []), &{&1, fragment})
      end)
  end

  defp base_filter_owner(resource, attachments) do
    # Spark merges fragment options in attachment order. The last declaration wins,
    # including when an attached native fragment explicitly sets the filter to nil.
    Enum.find(Enum.reverse(attachments), resource, fn fragment ->
      match?(
        {:ok, _},
        Spark.Dsl.Extension.fetch_opt(fragment.spark_dsl_config(), [:resource], :base_filter)
      )
    end)
  end

  defp expression_nodes(nodes) do
    Enum.flat_map(nodes || [], fn
      %Node{name: "dsl", children: children} ->
        expression_nodes(children)

      %Node{name: "calculations", children: children} ->
        Enum.filter(children || [], &(&1.name == "calculate"))

      %Node{name: "aggregates"} = node ->
        [node]

      %Node{name: "actions", children: children} ->
        Enum.filter(children || [], &(&1.name in ["read", "create"]))

      %Node{name: "relationships", children: children} ->
        Enum.filter(children || [], &(&1.name in ~w(belongs_to has_one has_many many_to_many)))

      %Node{name: "resource", children: children} ->
        Enum.filter(children || [], &(&1.name == "base_filter"))

      _ ->
        []
    end)
  end

  defp expressions(%Node{name: "base_filter"} = node, resource),
    do: [{node, filter_statement(Info.base_filter(resource)), resource, []}]

  defp expressions(%Node{name: "calculate", arguments: [{:symbol, name} | _]} = node, resource) do
    case Info.calculation(resource, name) do
      %{calculation: {Ash.Resource.Calculation.Expression, options}, arguments: arguments} ->
        [{expression_arguments(node, arguments), options[:expr], resource, []}]

      _ ->
        []
    end
  end

  defp expressions(%Node{name: "aggregates", children: children}, resource),
    do: Enum.flat_map(children || [], &aggregate_expressions(&1, resource))

  defp expressions(%Node{name: "read", arguments: [{:symbol, name} | _]} = node, resource) do
    case Info.action(resource, String.to_existing_atom(name), :read) do
      %{filters: filters, arguments: arguments} ->
        for {source, expression, target, parents} <-
              filter_expressions(node, filters, resource, []),
            do: {expression_arguments(source, arguments), expression, target, parents}

      _ ->
        []
    end
  end

  defp expressions(%Node{name: "create", arguments: [{:symbol, name} | _]} = node, resource) do
    case Info.action(resource, String.to_existing_atom(name), :create) do
      %{upsert_condition: condition, arguments: arguments} when not is_nil(condition) ->
        source = Enum.find(node.children || [], node, &(&1.name == "upsert_condition"))
        [{expression_arguments(source, arguments), condition, resource, []}]

      _ ->
        []
    end
  end

  defp expressions(%Node{arguments: [{:symbol, name} | _]} = node, resource) do
    case Info.relationship(resource, name) do
      %{filters: filters, destination: destination} ->
        filter_expressions(node, filters, destination, [resource])

      _ ->
        []
    end
  end

  defp expressions(_node, _resource), do: []

  defp aggregate_expressions(%Node{arguments: [{:symbol, name} | _]} = node, resource) do
    with %Aggregate{} = aggregate <- Info.aggregate(resource, name),
         target when not is_nil(target) <-
           aggregate.resource || Info.related(resource, aggregate.relationship_path) do
      children = node.children || []
      filter_node = Enum.find(children, node, &(&1.name == "filter"))
      join_nodes = Enum.filter(children, &(&1.name == "join_filter"))

      joins =
        for {join_node, join} <- Enum.zip(join_nodes, aggregate.join_filters),
            [target | parents] <- [join_filter_scope(resource, join.relationship_path)] do
          {join_node, filter_statement(join.filter), target, parents}
        end

      [{filter_node, filter_statement(aggregate.filter), target, [resource]} | joins]
    else
      _ -> []
    end
  end

  defp aggregate_expressions(_node, _resource), do: []

  defp join_filter_scope(resource, path) do
    Enum.reduce_while(path, [resource], fn relationship, [current | _] = stack ->
      case Info.relationship(current, relationship) do
        %{destination: destination} -> {:cont, [destination | stack]}
        nil -> {:halt, []}
      end
    end)
  end

  defp filter_expressions(node, filters, resource, parents) do
    children = Enum.filter(node.children || [], &(&1.name == "filter"))

    Enum.zip_with(children, filters, fn child, filter ->
      {child, filter_statement(filter.filter), resource, parents}
    end)
  end

  defp filter_statement(value, kind \\ :filter)

  defp filter_statement(value, kind)
       when is_list(value) or (is_map(value) and not is_struct(value)),
       do: {:filter_statement, kind, value}

  defp filter_statement(value, _kind), do: value

  defp hydrate({:filter_statement, kind, value}, resource, parents) do
    input? = kind == :filter_input

    Ash.Filter.parse(resource, value, %{
      parent_stack: parents,
      public?: input?,
      input?: input?,
      structured_reference_errors?: true
    })
  rescue
    # Values that depend on a runtime template may not be cast until the read runs.
    _error -> :unknown
  end

  defp hydrate(expression, resource, parents) do
    Ash.Filter.hydrate_refs(expression, %{
      resource: resource,
      data_layer: Ash.DataLayer.data_layer(resource),
      parent_stack: parents,
      eval?: true,
      structured_reference_errors?: true
    })
  rescue
    # Some expressions need an action-specific template or query context.
    _error -> :unknown
  end

  defp error_range(source, %NoSuchAction{type: :read, action: action, relationship_path: path}) do
    unique_option_token(source, tokens(source, :expression_reference_tokens), action) ||
      aggregate_read_path_range(source, path)
  end

  defp error_range(source, %MissingAggregateReadArguments{terminal?: true} = error) do
    unique_option_token(source, tokens(source, :expression_reference_tokens), error.action) ||
      aggregate_read_path_range(source, error.relationship_path) ||
      aggregate_resource_range(source, error.resource)
  end

  defp error_range(source, %type{relationship_path: [_ | _] = path})
       when type in [MissingAggregateReadArguments, NoReadAction],
       do: aggregate_read_path_range(source, path)

  defp error_range(source, %type{resource: resource})
       when type in [NoReadAction, NoSuchResource] and is_atom(resource),
       do: aggregate_resource_range(source, resource)

  defp error_range(source, %NoSuchFunction{function: function}),
    do: expression_call_range(source, function)

  defp error_range(source, %InvalidExpression{expression: %Ash.Query.Call{name: name}}),
    do: expression_call_range(source, name)

  defp error_range(source, %NoSuchInput{calculation: name, input: key}),
    do: calculation_input_range(source, name, key)

  defp error_range(source, %InvalidCalculationArgument{calculation: name, field: key}),
    do: calculation_input_range(source, name, key)

  defp error_range(source, %NoSuchFilterPredicate{key: key}),
    do: reference_range(source, key, [], :exact)

  defp error_range(source, %InvalidFilterReference{field: field}),
    do: reference_range(source, field, [], :exact)

  defp error_range(source, %NoSuchField{field: field, relationship_path: path}),
    do: reference_range(source, field, path, :exact)

  defp error_range(source, %NoSuchRelationship{
         relationship: relationship,
         relationship_path: path
       }),
       do: reference_range(source, relationship, path, :prefix)

  defp aggregate_resource_range(source, resource) do
    aliases = Map.get(source, :completion_aliases, %{})

    aliases =
      if owner = Map.get(source, :lexical_module),
        do: Map.put(aliases, "__MODULE__", owner),
        else: aliases

    names = [Atom.to_string(resource) | Aliases.completion_names(inspect(resource), aliases)]

    Enum.find_value(tokens(source, :expression_reference_tokens), fn
      {name, {line, column}} ->
        if name in names, do: range(line, column, name)

      {name, _position, parts} ->
        if name in names do
          {name, {line, column}} = List.last(parts)
          range(line, column, name)
        end
    end)
  end

  defp aggregate_read_path_range(_source, []), do: nil

  defp aggregate_read_path_range(source, path) do
    {prefix, [name]} = Enum.split(path, -1)
    reference_range(source, name, prefix, :prefix)
  end

  defp expression_call_range(source, function) do
    name = to_string(function)

    source
    |> tokens(:expression_call_tokens)
    |> Enum.find_value(fn
      {token, {line, column}} ->
        if String.ends_with?("." <> token, "." <> name), do: range(line, column, token)

      {token, _position, parts} ->
        if String.ends_with?("." <> token, "." <> name) do
          offset = Parser.utf16_length(token) - Parser.utf16_length(name)
          {line, column} = part_position(parts, offset)
          range(line, column, name)
        end
    end)
  end

  defp calculation_input_range(source, name, key) do
    calls =
      [source | List.wrap(Map.get(source, :children))]
      |> Enum.flat_map(&Map.fetch!(&1, :expression_input_tokens))
      |> Enum.filter(fn {call, _, _} -> call == to_string(name) end)

    arguments =
      for {_, _call, keys} <- calls,
          {spelling, position} = token <- keys,
          input_key(spelling, position, source.file) == to_string(key),
          do: token

    case {arguments, calls} do
      {[{spelling, {line, column}}], _} ->
        range(line, column, spelling)

      {[], [{_, {spelling, {line, column}}, _}]} ->
        range(line, column, spelling)

      {[], [{_, {_spelling, _position, parts}, _}]} ->
        {part, {line, column}} = List.last(parts)
        range(line, column, part)

      {[], []} ->
        reference_range(source, name, [], :exact)

      _ ->
        nil
    end
  end

  defp input_key(":" <> _ = key, position, file), do: elem(Parser.symbol!(key, file, position), 1)

  defp input_key("'" <> _ = key, position, file),
    do: elem(Parser.symbol_key!(key, file, position), 1)

  defp input_key("\"" <> _ = key, position, file), do: Parser.string!(key, file, position)

  defp input_key(key, _position, _file), do: String.normalize(key, :nfc)

  defp reference_range(source, name, path, match) do
    name = to_string(name)
    full_path = Enum.map(List.wrap(path), &to_string/1) ++ [name]
    tokens = tokens(source, :expression_reference_tokens)

    Enum.find_value(tokens, &path_range(&1, full_path, match)) ||
      Enum.find_value(tokens, &symbol_range(&1, name, source.file))
  end

  defp path_range({token, position}, path, match),
    do: path_range({token, position, [{token, position}]}, path, match)

  defp path_range({token, _position, locations}, path, match) do
    parts = String.split(token, ".")
    candidates = if match == :prefix, do: Enum.take(parts, length(path)), else: parts

    if Enum.map(candidates, &String.normalize(&1, :nfc)) == path do
      {prefix, [field]} = Enum.split(candidates, -1)
      offset = Enum.reduce(prefix, 0, &(Parser.utf16_length(&1) + 1 + &2))
      {line, column} = part_position(locations, offset)
      range(line, column, field)
    end
  end

  defp part_position([{part, {line, column}} | rest], offset) do
    width = Parser.utf16_length(part)
    if offset < width, do: {line, column + offset}, else: part_position(rest, offset - width)
  end

  defp symbol_range({":" <> token = authored, {line, column}}, name, file) do
    if Parser.symbol!(authored, file, {line, column}) == {:symbol, name} do
      range(line, column + 1, token)
    end
  end

  defp symbol_range({token, {line, column}}, name, _file) do
    if String.normalize(token, :nfc) == name, do: range(line, column, token)
  end

  defp symbol_range(_token, _name, _file), do: nil

  defp tokens(source, key) do
    [source | List.wrap(Map.get(source, :children))]
    |> Enum.flat_map(&Map.fetch!(&1, key))
    |> Enum.sort_by(&elem(&1, 1))
  end

  defp range(line, column, token),
    do: %{line: line, column: column, end_column: column + Parser.utf16_length(token)}
end
