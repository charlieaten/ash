# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Completion.Fields do
  @moduledoc false

  alias Ash.SparkFile.{
    ActionGuards,
    Aliases,
    Behaviors,
    Declarations,
    Expression,
    Identifier,
    Literal,
    Parser,
    Parser.Node,
    Pipelines,
    ResourceReferences,
    ResourceSyntax,
    Types
  }

  alias Ash.SparkFile.Completion.Compiled

  require Literal

  @field_sections ["attributes", "relationships", "calculations", "aggregates"]
  @aggregate_kinds Map.new(
                     ~w(count exists first sum max min avg list)a,
                     &{Atom.to_string(&1), &1}
                   )
  @reserved ~w(actor arg context true false nil if cond not in and or do else end)

  @actions ~w(read create update destroy action)

  @sort_directions ~w(asc desc asc_nils_first asc_nils_last desc_nils_first desc_nils_last)

  def items(root, path, segments, sources, registered_extensions, bindings, compiled_names) do
    {segments, upsert?} =
      case segments do
        [:upsert_condition | rest] -> {rest, List.last(path).name == "create"}
        _ -> {segments, upsert_condition?(path)}
      end

    sort_mode = if :public_sort in segments, do: :public_sort, else: :sort
    segments = List.delete(segments, :public_sort)

    case List.pop_at(segments, -1) do
      {{:argument, spelling}, _scope} ->
        expression_input_items(root, path, sources, spelling, registered_extensions, bindings)

      {{:behavior_fields, groups, selected}, _scope} ->
        behavior_field_items(
          root,
          path,
          groups,
          selected,
          sources,
          registered_extensions,
          bindings
        )

      {{:filter_keys, selectors}, scope} ->
        filter_items(
          root,
          path,
          selectors,
          sources,
          registered_extensions,
          bindings,
          compiled_names,
          scope
        )

      {{:filter_input_keys, selectors}, scope} ->
        filter_items(
          root,
          path,
          selectors,
          sources,
          registered_extensions,
          bindings,
          compiled_names,
          scope,
          :public
        )

      {{:sort_fields, relationships}, scope} ->
        sort_items(
          root,
          path,
          scope ++ relationships,
          sources,
          registered_extensions,
          bindings,
          sort_mode
        )

      {{:quoted_sort_fields, relationships}, scope} ->
        sort_items(
          root,
          path,
          scope ++ relationships,
          sources,
          registered_extensions,
          bindings,
          :public_sort,
          :quoted
        )

      {{kind, relationships, spelling}, scope}
      when kind in [:aggregate_target, :relationship_target] ->
        aggregate_targets(
          root,
          path,
          scope,
          relationships,
          spelling,
          sources,
          registered_extensions,
          bindings,
          compiled_names,
          kind
        )

      {{:join_target, name, spelling}, _scope} ->
        [relationship_target(name, spelling)]

      {:aggregate_read_action, scope} ->
        for %{name: name, requires_inputs?: required?} <-
              scoped_read_actions(root, path, scope, sources, registered_extensions, bindings),
            not required?,
            uniq: true,
            do: symbol_item(name)

      {:aggregate_field, scope} ->
        scoped_fields(root, path, scope, sources, registered_extensions, bindings, :aggregate)

      {{:policy_changing_attributes, selected, spelling}, []} ->
        fields =
          behavior_field_items(
            root,
            path,
            [:attributes],
            selected,
            sources,
            registered_extensions,
            bindings
          )

        if spelling == :both do
          fields ++
            Enum.map(fields, fn %{label: ":" <> key} ->
              %{label: key, kind: 10, insertText: key <> ": ["}
            end)
        else
          fields
        end

      {{:policy_load_path, load_path}, []} ->
        policy_load_fields(root, load_path, sources, registered_extensions, bindings)

      {{:managed_action, relationship, key, operation, index, arity}, []} ->
        with {:ok, module} <- resource_name(root) do
          {modules, schemas} = field_inventory(root, sources, registered_extensions, bindings)
          fields = fields_for(module, modules, schemas, MapSet.new(), :expression)

          with %{relationship_kind: kind} = field <- Map.get(fields, relationship),
               {scope, type} <-
                 ResourceReferences.managed_action_slot(key, operation, kind, index, arity) do
            target = if scope == :join, do: field.join_resource, else: field.destination

            typed_action_items(
              target,
              Atom.to_string(type),
              modules,
              registered_extensions,
              bindings
            )
          else
            _ -> []
          end
        else
          _ -> []
        end

      {{:related_change_actions, relationship, type}, []} ->
        related_change_actions(root, relationship, type, sources, registered_extensions, bindings)

      {{:validation_actions, selected}, []} ->
        validation_action_items(root, selected, sources, registered_extensions, bindings)

      {{:policy_actions, types, selected}, []} ->
        action_name_items(root, types, selected, sources, registered_extensions, bindings)

      {kind, scope}
      when kind in [:reference_field, :atomic_reference_field, :attribute_field] ->
        scoped_fields(root, path, scope, sources, registered_extensions, bindings, kind)

      {{:publication_topic, nested?}, scope} ->
        fields =
          scoped_fields(root, path, scope, sources, registered_extensions, bindings, :aggregate)

        special = Enum.map(["_pkey", "_tenant"], &symbol_item/1)
        optional = if nested?, do: [%{label: "nil", kind: 12, insertText: "nil"}], else: []
        fields ++ special ++ optional

      {{:read_lookup_fields, selected}, scope} ->
        scoped_fields(
          root,
          path,
          scope,
          sources,
          registered_extensions,
          bindings,
          :read_lookup,
          selected
        )

      {{:query_fields, purpose, selected}, scope} ->
        scoped_fields(
          root,
          path,
          scope,
          sources,
          registered_extensions,
          bindings,
          purpose,
          selected
        )

      {{:query_load_entry, name, selected, form}, scope} ->
        scoped_load_entry(
          root,
          path,
          scope,
          sources,
          registered_extensions,
          bindings,
          name,
          selected,
          form
        )

      {{:sort_calculation_inputs, name, relationships, selected}, scope} ->
        sort_calculation_items(
          root,
          path,
          scope ++ relationships,
          sources,
          registered_extensions,
          bindings,
          name,
          selected,
          sort_mode
        )

      {{:calculation_call_inputs, name, relationships, selected}, scope} ->
        calculation_call_items(
          root,
          path,
          scope,
          sources,
          registered_extensions,
          bindings,
          name,
          relationships,
          selected
        )

      {{:expression_argument, name, relationships, index, arguments, field_path, fallback}, scope} ->
        expression_argument_items(
          root,
          path,
          scope,
          {name, relationships, index, arguments, field_path, fallback},
          sources,
          registered_extensions,
          bindings,
          compiled_names
        )

      {{:comparison_values, field, spelling, selected}, scope} ->
        values =
          completion_values(root, path, scope, sources, registered_extensions, bindings, fn
            stack, scope, modules, schemas ->
              {name, relationships} = List.pop_at(field, -1)
              Map.get(fields_at(stack, scope ++ relationships, modules, schemas), name)
          end)

        literals = literal_items(values, spelling, selected)

        if spelling == :bare do
          literals ++
            field_items(
              root,
              path,
              scope,
              sources,
              registered_extensions,
              bindings,
              upsert?,
              compiled_names
            )
        else
          literals
        end

      {{:filter_values, selectors, spelling, selected, visibility}, scope} ->
        values =
          completion_values(root, path, scope, sources, registered_extensions, bindings, fn
            stack, scope, modules, schemas ->
              filter_value_field(stack, scope, selectors, modules, schemas, visibility)
          end)

        literal_items(values, spelling, selected)

      {:upsert_conflict_field, []} ->
        if upsert?,
          do: scoped_fields(root, path, [], sources, registered_extensions, bindings, :selection),
          else: []

      {:query_calculations, scope} ->
        scoped_fields(root, path, scope, sources, registered_extensions, bindings, :calculation)

      {{:aggregate_options, name, selected}, _scope} ->
        aggregate_options(name, selected)

      {{:query_build_options, selected}, _scope} ->
        option_items(Keyword.keys(Ash.Query.Aggregate.build_opts()), selected)

      {{:aggregate_values, values}, _scope} ->
        Enum.map(values, &%{label: &1, kind: 12, insertText: &1})

      {:sort_directions, _scope} ->
        Enum.map(@sort_directions, &%{label: ":" <> &1, kind: 12, insertText: ":" <> &1})

      _ ->
        field_items(
          root,
          path,
          segments,
          sources,
          registered_extensions,
          bindings,
          upsert?,
          compiled_names
        )
    end
  end

  defp aggregate_targets(
         root,
         path,
         scope,
         relationships,
         spelling,
         sources,
         extensions,
         bindings,
         compiled_names,
         kind
       ) do
    with {:ok, module} <- resource_name(root),
         {:ok, scope} <- expression_scope(path, scope ++ relationships) do
      {modules, schemas} = field_inventory(root, sources, extensions, bindings)

      related =
        for {name, %{section: "relationships"}} <-
              Enum.sort(
                fields_at(
                  [module],
                  scope,
                  modules,
                  schemas,
                  expression_mode(root, path, sources, extensions, bindings)
                )
              ),
            relationships == [] or spelling == :list or Identifier.field?(name),
            do: relationship_target(name, spelling)

      if kind == :aggregate_target and relationships == [] and spelling == :bare do
        spark_resources = for {name, %Node{name: "resource"}} <- modules, do: name

        resources =
          spark_resources
          |> Enum.concat(Map.get(compiled_names.(), :resource, []))
          |> Enum.uniq()
          |> Enum.sort()
          |> Enum.map(&%{label: &1, kind: 9, insertText: &1})

        related ++ resources
      else
        related
      end
    else
      _ -> []
    end
  end

  defp relationship_target(name, :bare) when is_binary(name) do
    if Identifier.field?(name),
      do: %{label: name, kind: 5, insertText: name},
      else: symbol_item(name)
  end

  defp relationship_target(name, _spelling), do: symbol_item(name)

  defp scoped_fields(root, path, scope, sources, extensions, bindings, purpose, selected \\ []) do
    with {:ok, module} <- resource_name(root),
         {:ok, scope} <- expression_scope(path, scope) do
      {mode, sections} =
        case purpose do
          purpose when purpose in [:aggregate, :read_lookup] ->
            {:filter, ["attributes", "calculations", "aggregates"]}

          :calculation ->
            {:expression, ["calculations"]}

          purpose when purpose in [:reference_field, :atomic_reference_field] ->
            {expression_mode(root, path, sources, extensions, bindings),
             reference_field_sections(purpose)}

          :attribute_field ->
            {:attributes, ["attributes"]}

          :selection ->
            {:filter, ["attributes"]}

          :load ->
            {:filter, @field_sections}
        end

      fields =
        if purpose == :load and Enum.any?(scope, &match?({:load_through, _, _}, &1)) do
          {modules, schemas, catalog} = load_inventory(root, sources, extensions, bindings)
          fields_at([module], scope, modules, schemas, {:load, catalog})
        else
          {modules, schemas} = field_inventory(root, sources, extensions, bindings)
          fields_at([module], scope, modules, schemas, mode)
        end

      selected = if purpose == :read_lookup, do: Enum.map(selected, &field_name/1), else: selected

      for {name, %{section: section} = field} <- Enum.sort(fields),
          section in sections and name not in selected,
          purpose != :read_lookup or field.filterable? not in [false, "false"],
          do: symbol_item(name)
    else
      _ -> []
    end
  end

  defp policy_load_fields(root, path, sources, extensions, bindings) do
    with {:ok, module} <- resource_name(root) do
      {modules, schemas, catalog} = load_inventory(root, sources, extensions, bindings)

      module
      |> policy_load_path(path, modules, schemas, catalog)
      |> Map.keys()
      |> Enum.sort()
      |> Enum.map(&symbol_item/1)
    else
      _ -> []
    end
  end

  defp load_inventory(root, sources, extensions, bindings) do
    project = Parser.project_declarations(sources.())
    {modules, schemas} = field_inventory(root, project, extensions, bindings)

    catalog =
      Enum.reduce(modules, Types.catalog(project), fn
        {name, %Node{name: "resource"} = resource}, catalog ->
          if Declarations.completion_data_layer(resource, project, extensions, bindings) ==
               :embedded do
            Map.put(catalog, name, {:embedded_resource, name})
          else
            catalog
          end

        _, catalog ->
          catalog
      end)

    {modules, schemas, catalog}
  end

  defp policy_load_path(module, path, modules, schemas, catalog) do
    fields = fields_for(module, modules, schemas, MapSet.new(), :filter)

    case path do
      [] ->
        fields

      [field | rest] ->
        case load_destination(Map.get(fields, field), :value, catalog) do
          destination when is_binary(destination) ->
            policy_load_path(destination, rest, modules, schemas, catalog)

          _ ->
            %{}
        end
    end
  end

  defp inspect_module(module) when is_atom(module), do: inspect(module)
  defp inspect_module(module), do: module

  defp scoped_load_entry(root, path, scope, sources, extensions, bindings, name, selected, form) do
    with {:ok, module} <- resource_name(root),
         {:ok, scope} <- expression_scope(path, scope) do
      {modules, schemas, catalog} = load_inventory(root, sources, extensions, bindings)
      fields = fields_at([module], scope, modules, schemas, {:load, catalog})

      case Map.get(fields, name) do
        %{section: "calculations", arguments: arguments} when form != :load_through ->
          calculation_input_items(["as" | arguments], selected)

        field when form in [:list, :load_through] ->
          kind = if form == :load_through, do: :calculation, else: :value

          case load_destination(field, kind, catalog) do
            {:union_load, members} ->
              variants = Map.keys(members)

              variants =
                if wildcard_resources(members, catalog) == [],
                  do: variants,
                  else: ["*" | variants]

              for member <- Enum.sort(variants -- selected), do: filter_item(member, 10)

            destination when is_binary(destination) or elem(destination, 0) == :shared_load ->
              fields = fields_at([destination], [], modules, schemas, :filter)

              for {name, %{section: section}} <- Enum.sort(fields), name not in selected do
                if section == "union_members", do: filter_item(name, 10), else: symbol_item(name)
              end

            _ ->
              []
          end

        _ ->
          []
      end
    else
      _ -> []
    end
  end

  defp calculation_call_items(
         root,
         path,
         scope,
         sources,
         extensions,
         bindings,
         name,
         relationships,
         selected
       ) do
    with {:ok, module} <- resource_name(root),
         {:ok, scope} <- expression_scope(path, scope) do
      {modules, schemas} = field_inventory(root, sources, extensions, bindings)
      fields = fields_at([module], scope ++ relationships, modules, schemas, :expression)

      case Map.get(fields, name) do
        %{section: "calculations", arguments: arguments} ->
          calculation_input_items(arguments, selected)

        _ ->
          expression_field_items(fields_at([module], scope, modules, schemas))
      end
    else
      _ -> []
    end
  end

  defp sort_calculation_items(
         root,
         path,
         scope,
         sources,
         extensions,
         bindings,
         name,
         selected,
         mode
       ) do
    with {:ok, module} <- resource_name(root),
         {:ok, scope} <- expression_scope(path, scope) do
      {modules, schemas} = field_inventory(root, sources, extensions, bindings)

      case Map.get(fields_at([module], scope, modules, schemas, mode), name) do
        %{section: "calculations", sortable?: true, arguments: arguments, public?: public?}
        when mode == :sort or public? ->
          calculation_input_items(arguments, selected)

        _ ->
          []
      end
    else
      _ -> []
    end
  end

  defp calculation_input_items(arguments, selected) do
    for key <- Enum.sort(Enum.uniq(arguments)), key not in selected, do: filter_item(key, 10)
  end

  defp scoped_read_actions(root, path, scope, sources, extensions, bindings) do
    with {:ok, module} <- resource_name(root),
         {:ok, scope} <- expression_scope(path, scope) do
      {modules, schemas} = field_inventory(root, sources, extensions, bindings)

      [module]
      |> resource_at(scope, modules, schemas, :expression)
      |> read_actions_for(modules, MapSet.new())
      |> Enum.uniq()
      |> Enum.sort_by(& &1.name)
    else
      _ -> []
    end
  end

  defp read_actions_for(module, modules, visited, kind \\ :resource) do
    module = canonical_module_name(module)

    if MapSet.member?(visited, module) do
      []
    else
      visited = MapSet.put(visited, module)

      case Map.fetch(modules, module) do
        {:ok, %Node{children: children} = declaration} ->
          read_actions(children) ++
            Enum.flat_map(
              Parser.resource_fragments(declaration),
              &read_actions_for(&1, modules, visited, :fragment)
            )

        :error when kind == :fragment ->
          case Compiled.fragment(module) do
            {:ok, config, attachments} ->
              Compiled.fragment_read_actions(config) ++
                Enum.flat_map(attachments, &read_actions_for(&1, modules, visited, :fragment))

            :error ->
              []
          end

        :error ->
          Compiled.read_actions(module)
      end
    end
  end

  defp read_actions(nodes) when is_list(nodes) do
    Enum.flat_map(nodes, fn
      %Node{name: "dsl", children: children} ->
        read_actions(children)

      %Node{name: "actions", children: children} = actions ->
        defaults = option(actions, "defaults", [])

        default_reads =
          if is_list(defaults) and Enum.any?(defaults, &(field_name(&1) == "read")),
            do: [%{name: "read", inputs: %{}, requires_inputs?: false}],
            else: []

        default_reads ++ Enum.flat_map(List.wrap(children), &read_action_details/1)

      _ ->
        []
    end)
  end

  defp read_actions(_), do: []

  defp read_action_details(
         %Node{name: "read", arguments: [name | _], children: children} = action
       ) do
    arguments = for %Node{name: "argument"} = argument <- List.wrap(children), do: argument

    required? =
      Enum.any?(arguments, fn argument ->
        option(argument, "allow_nil?", true) in ["false", false] and
          option(argument, "default", nil) in ["nil", nil]
      end)

    inputs =
      Map.new(
        for %Node{arguments: [name, type | _]} = argument <- arguments,
            option(argument, "public?", true) not in ["false", false],
            name = field_name(name) do
          {name, %{type: type, constraints: Types.declaration_constraints(argument)}}
        end
      )

    explicit = for %Node{arguments: [field | _]} <- arguments, do: field_name(field)
    generated = read_lookup_fields(action) -- explicit

    if name = field_name(name) do
      inputs = Enum.reduce(generated, inputs, &Map.put(&2, &1, :lookup_field))
      [%{name: name, inputs: inputs, requires_inputs?: required? or generated != []}]
    else
      []
    end
  end

  defp read_action_details(_), do: []

  defp aggregate_options(name, selected) do
    internal = [:agg_name, :path, :resource, :related?]
    internal = if name == "custom_aggregate", do: internal, else: [:implementation | internal]

    mutually_exclusive = [
      {"field", "expr"},
      {"field", "expr_type"},
      {"expr", "field"},
      {"expr_type", "field"},
      {"query", "filter"},
      {"filter", "query"}
    ]

    omitted =
      for {present, alternative} <- mutually_exclusive,
          present in selected,
          do: alternative

    option_items(
      [:filter | Ash.Query.Aggregate.opt_keys()] -- internal,
      selected ++ omitted
    )
  end

  defp option_items(options, selected) do
    for name <- options |> Enum.map(&Atom.to_string/1) |> Enum.sort(),
        name not in selected,
        do: %{label: name, kind: 10, insertText: name <> ": "}
  end

  defp expression_input_items(
         root,
         path,
         sources,
         spelling,
         extensions,
         bindings,
         type_context \\ :untyped
       )

  defp expression_input_items(
         root,
         [%Node{name: "dsl"} | path],
         sources,
         spelling,
         extensions,
         bindings,
         type_context
       ),
       do:
         expression_input_items(root, path, sources, spelling, extensions, bindings, type_context)

  defp expression_input_items(
         root,
         [%Node{name: section}, step | _],
         sources,
         spelling,
         extensions,
         bindings,
         type_context
       )
       when section in ["changes", "preparations", "validations"] do
    {_types, callers} = global_behavior_context(root, step, sources, extensions, bindings)

    callers
    |> Enum.map(fn {consumer, action} ->
      argument_names_for_resource(action.argument_fields, type_context, consumer)
    end)
    |> common_names()
    |> Enum.flat_map(&argument_item(&1, spelling))
  end

  defp expression_input_items(
         root,
         path,
         sources,
         spelling,
         _extensions,
         _bindings,
         type_context
       ),
       do: argument_items(root, path, sources, spelling, type_context)

  defp argument_items(root, path, sources, spelling, type_context \\ :untyped)

  defp argument_items(root, [%Node{name: "dsl"} | path], sources, spelling, type_context),
    do: argument_items(root, path, sources, spelling, type_context)

  defp argument_items(
         root,
         [%Node{name: "pipelines"}, %Node{name: "pipeline", arguments: [name]}, step | _],
         sources,
         spelling,
         type_context
       ) do
    root
    |> pipeline_argument_names(
      field_name(name),
      step,
      Parser.project_declarations(sources.()),
      type_context
    )
    |> Enum.flat_map(&argument_item(&1, spelling))
  end

  defp argument_items(root, path, sources, spelling, type_context) do
    declarations = Parser.project_declarations(sources.())

    root
    |> lexical_argument_fields(path, declarations)
    |> scoped_argument_names(type_context, root, declarations)
    |> Enum.sort()
    |> Enum.flat_map(&argument_item(&1, spelling))
  end

  defp lexical_argument_fields(root, path, project) do
    case argument_owner(path) do
      %Node{} = owner ->
        authored = complete_declaration(root, owner, project)

        [owner, authored]
        |> Enum.flat_map(&argument_fields/1)
        |> Enum.uniq_by(&elem(&1, 0))

      nil ->
        []
    end
  end

  defp pipeline_argument_names(root, pipeline, step, project, type_context) do
    root
    |> pipeline_callers(pipeline, step, project)
    |> Enum.map(fn {consumer, action} ->
      argument_names_for_resource(action.argument_fields, type_context, consumer)
    end)
    |> common_names()
  end

  defp common_names(names) do
    case Enum.map(names, &MapSet.new/1) do
      [first | rest] -> rest |> Enum.reduce(first, &MapSet.intersection/2) |> Enum.sort()
      [] -> []
    end
  end

  defp pipeline_callers(root, pipeline, step, project) do
    step_guard = completion_guard(complete_declaration(root, step, project), step)

    for consumer <- resource_consumers(root, project),
        action <-
          resource_declarations(consumer, project, "actions", :all, &Ash.Resource.Info.actions/1),
        {names, info} <- [pipeline_action(action)],
        pipeline in names,
        pipeline_step_runs?(step.name, info.type),
        ActionGuards.possible?(step_guard, info.name),
        do: {consumer, info}
  end

  @doc false
  def shared_change_callers(root, path, project, extensions, bindings) do
    case path do
      [%Node{name: "changes"}, %Node{name: "change"} = step] ->
        {_types, callers} = global_behavior_context(root, step, project, extensions, bindings)
        callers

      [
        %Node{name: "pipelines"},
        %Node{name: "pipeline", arguments: [{:symbol, name}]} = definition,
        %Node{name: "change"} = step
      ] ->
        effective_pipeline_callers(root, name, definition, step, project)

      _ ->
        []
    end
  end

  defp effective_pipeline_callers(root, name, definition, step, project) do
    project = Enum.uniq_by(project ++ [root], &{&1.name, &1.arguments})
    hosts = Pipelines.definition_hosts(root, definition, project)

    for {consumer, info} <- pipeline_callers(root, name, step, project),
        {:ok, host} <- [resource_name(consumer)],
        host in hosts,
        do: {consumer, info}
  end

  defp complete_declaration(root, partial, project) do
    Enum.find_value(project, partial, fn node ->
      if node.name == root.name && node.arguments == root.arguments,
        do: Parser.declaration_at(node.children, partial)
    end)
  end

  defp resource_consumers(%Node{name: "fragment", arguments: [name, "for", "resource"]}, project) do
    modules =
      for node <- project, {:ok, module} <- [resource_name(node)], into: %{}, do: {module, node}

    for %Node{name: "resource"} = node <- project,
        attaches_fragment?(node, canonical_module_name(name), modules, MapSet.new()),
        do: node
  end

  defp resource_consumers(root, _project), do: [root]

  def policy_resource_contexts(
        %Node{name: "fragment", arguments: [_, "for", "resource"]} = root,
        selected,
        sources
      ) do
    case resource_consumers(root, Parser.project_declarations(sources.())) do
      [] when not is_nil(selected) ->
        Enum.sort(selected)

      [] ->
        [root]

      consumers ->
        for consumer <- Enum.sort_by(consumers, & &1.arguments),
            {:ok, module} <- [resource_name(consumer)],
            is_nil(selected) || MapSet.member?(selected, module),
            do: consumer
    end
  end

  def policy_resource_contexts(root, _selected, _sources), do: [root]

  def field_policy_items(root, selected, sources, extensions, bindings) do
    selected = reference_names(selected)
    {modules, schemas} = field_inventory(root, sources, extensions, bindings)
    project = Map.values(modules)

    names =
      for host <- resource_contexts(root, modules),
          {:ok, name} <- [resource_name(host)] do
        include_private? = private_policy_fields?(host, project)

        for {name, %{section: section, public?: public?} = field} <-
              fields_for(name, modules, schemas, MapSet.new(), :expression),
            section in ["attributes", "calculations", "aggregates"],
            public? || include_private?,
            !Map.get(field, :primary_key?, false),
            do: name
      end

    if "*" in selected do
      []
    else
      ["*" | common_names(names)]
      |> Enum.reject(&(&1 in selected))
      |> Enum.map(&symbol_item/1)
    end
  end

  @default_behavior_types Map.new(
                            [
                              change: Ash.Resource.Change.schema(),
                              prepare: Ash.Resource.Preparation.schema(),
                              validate: Ash.Resource.Validation.opt_schema()
                            ],
                            fn {name, schema} ->
                              {Atom.to_string(name),
                               Enum.map(schema[:on][:default], &Atom.to_string/1)}
                            end
                          )

  defp global_behavior_context(root, step, sources, extensions, bindings) do
    project = if is_function(sources), do: Parser.project_declarations(sources.()), else: sources
    project = Enum.uniq_by(project ++ [root], &{&1.name, &1.arguments})
    behavior = complete_declaration(root, step, project)

    types =
      behavior
      |> option("on", Map.get(@default_behavior_types, step.name, []))
      |> reference_names()

    guard = completion_guard(behavior, step)
    {modules, _schemas} = field_inventory(root, project, extensions, bindings)
    consumers = resource_consumers(root, project)

    callers =
      if Enum.all?(consumers, &known_action_fragments?(&1, modules)) do
        for consumer <- consumers,
            {:ok, module} <- [resource_name(consumer)],
            {actions, _} = interface_action_candidates(module, modules, extensions, bindings),
            action <- actions,
            action.type in types,
            step.name != "validate" || !action.skip_global_validations?,
            ActionGuards.possible?(guard, action.name),
            do: {consumer, action}
      else
        []
      end

    {types, callers}
  end

  defp completion_guard(complete_step, cursor_step) do
    index = cursor_step |> option("where", nil) |> Parser.where_cursor_index()
    complete_step |> option("where", nil) |> ActionGuards.before_condition(index)
  end

  defp known_action_fragments?(resource, modules) do
    resource
    |> Parser.resource_fragments()
    |> Enum.map(&canonical_module_name/1)
    |> Declarations.fragment_order(fn fragment ->
      fragment
      |> fragment_attachments(modules)
      |> Enum.map(&canonical_module_name/1)
    end)
    |> Enum.all?(fn fragment ->
      match?(%Node{name: "fragment"}, Map.get(modules, fragment)) ||
        match?({:ok, _, _}, Compiled.fragment(fragment))
    end)
  end

  defp private_policy_fields?(host, project) do
    values =
      resource_declarations(host, project, "field_policies", "private_fields", fn config ->
        List.wrap(Spark.Dsl.Extension.get_opt(config, [:field_policies], :private_fields, nil))
      end)

    case List.last(values) do
      %Node{arguments: [value]} -> field_name(value) == "include"
      nil -> Ash.Policy.Info.private_fields_policy(%{}) == :include
      value -> value == :include
    end
  end

  defp pipeline_action(%Node{name: type} = action) do
    action_name = action.arguments |> List.first() |> field_name()

    names =
      for %Node{name: "pipe_through", arguments: [names | _]} = reference <- action.children || [],
          ActionGuards.possible?(option(reference, "where", nil), action_name),
          name <- reference_names(names),
          do: name

    {names,
     %{
       name: action_name,
       type: type,
       argument_fields: argument_fields(action),
       upsert?: option(action, "upsert?", false) in [true, "true"]
     }}
  end

  defp pipeline_action(%{type: type, arguments: arguments} = action) do
    steps = Map.get(action, :changes, []) ++ Map.get(action, :preparations, [])

    names =
      for %Ash.Resource.Actions.PipeThrough{names: names, where: conditions} <- steps,
          ActionGuards.possible?(conditions, action.name),
          name <- names,
          do: Atom.to_string(name)

    {names,
     %{
       name: Atom.to_string(action.name),
       type: Atom.to_string(type),
       argument_fields: Enum.map(arguments, &{Atom.to_string(&1.name), &1}),
       upsert?: Map.get(action, :upsert?, false)
     }}
  end

  defp reference_names({:list, values}), do: reference_names(values)
  defp reference_names(values), do: Enum.flat_map(List.wrap(values), &List.wrap(field_name(&1)))

  defp pipeline_step_runs?("change", type), do: type in ~w(create update destroy)
  defp pipeline_step_runs?("prepare", type), do: type in ~w(read action)
  defp pipeline_step_runs?("validate", type), do: type in @actions
  defp pipeline_step_runs?(_, _), do: false

  defp argument_owner([%Node{name: "actions"}, %Node{name: name} = owner | _])
       when name in @actions,
       do: owner

  defp argument_owner([%Node{name: "calculations"}, %Node{name: "calculate"} = owner | _]),
    do: owner

  defp argument_owner(_), do: nil

  defp argument_names(owner), do: argument_names_for_type(argument_fields(owner), :untyped)

  defp argument_fields(%Node{children: children} = owner) do
    explicit =
      for %Node{name: "argument", arguments: [name | rest]} = argument <- children || [] do
        metadata = %{
          type: List.first(rest),
          constraints: option(argument, "constraints", []),
          public?: option(argument, "public?", true) not in [false, "false"],
          node: argument
        }

        {field_name(name), metadata}
      end

    generated = Enum.map(read_lookup_fields(owner), &{&1, :lookup_field})
    Enum.uniq_by(explicit ++ generated, &elem(&1, 0))
  end

  defp argument_fields(_), do: []

  defp argument_names_for_type(arguments, :untyped), do: Enum.map(arguments, &elem(&1, 0))

  defp scoped_argument_names(arguments, :untyped, _root, _project),
    do: argument_names_for_type(arguments, :untyped)

  defp scoped_argument_names(arguments, type_context, root, project) do
    consumers =
      case resource_consumers(root, project) do
        [] -> [root]
        consumers -> consumers
      end

    consumers
    |> Enum.map(&argument_names_for_resource(arguments, type_context, &1))
    |> common_names()
  end

  defp argument_names_for_resource(arguments, :untyped, _resource),
    do: argument_names_for_type(arguments, :untyped)

  defp argument_names_for_resource(arguments, {types, catalog, modules, schemas}, resource) do
    arguments
    |> resource_argument_fields(resource, modules, schemas)
    |> filter_argument_fields(types, catalog)
    |> Map.keys()
  end

  defp resource_argument_fields(arguments, resource, modules, schemas) do
    fields =
      with true <- Enum.any?(arguments, &match?({_, :lookup_field}, &1)),
           {:ok, module} <- resource_name(resource) do
        typed_fields_at([module], [], modules, schemas)
      else
        _ -> %{}
      end

    arguments
    |> Map.new(fn
      {name, :lookup_field} ->
        # Ash copies the lookup field's type to the generated argument.
        {name, Map.take(Map.get(fields, name, %{}), [:type, :constraints])}

      argument ->
        argument
    end)
  end

  defp read_lookup_fields(%Node{name: "read"} = action) do
    values =
      case option(action, "get_by", nil) do
        {:list, fields} -> fields
        fields -> List.wrap(fields)
      end

    for value <- values,
        not Parser.cursor_placeholder?(value),
        name = field_name(value),
        uniq: true,
        do: name
  end

  defp read_lookup_fields(_), do: []

  defp argument_item(name, :dot) do
    if Identifier.field?(name), do: [argument_item(name, name)], else: []
  end

  defp argument_item(name, :symbol) do
    symbol = if Identifier.field?(name), do: ":" <> name, else: ":" <> Jason.encode!(name)
    [argument_item(symbol, symbol)]
  end

  defp argument_item(name, :quoted) do
    encoded = Jason.encode!(name)
    [argument_item(name, binary_part(encoded, 1, byte_size(encoded) - 2))]
  end

  defp argument_item(name, insert), do: %{label: name, kind: 6, insertText: insert}

  defp behavior_field_items(
         root,
         [%Node{name: "dsl"} | path],
         groups,
         selected,
         sources,
         extensions,
         bindings
       ),
       do: behavior_field_items(root, path, groups, selected, sources, extensions, bindings)

  defp behavior_field_items(
         root,
         [%Node{name: section}, step | _],
         groups,
         selected,
         sources,
         extensions,
         bindings
       )
       when section in ["changes", "preparations", "validations"] and
              groups in [[:action_inputs], [:arguments]] do
    validation_input_items(root, {:global, step}, groups, selected, sources, extensions, bindings)
  end

  defp behavior_field_items(
         root,
         [%Node{name: "pipelines"}, %Node{name: "pipeline", arguments: [name]}, step | _],
         groups,
         selected,
         sources,
         extensions,
         bindings
       )
       when groups in [[:action_inputs], [:arguments]] do
    validation_input_items(
      root,
      {:pipeline, field_name(name), step},
      groups,
      selected,
      sources,
      extensions,
      bindings
    )
  end

  defp behavior_field_items(root, path, [:action_inputs], selected, sources, extensions, bindings) do
    type = path |> argument_owner() |> then(&(&1 && &1.name))

    behavior_field_items(
      root,
      path,
      Behaviors.action_inputs(type),
      selected,
      sources,
      extensions,
      bindings
    )
  end

  defp behavior_field_items(
         root,
         _path,
         [:arithmetic_attributes],
         _selected,
         sources,
         extensions,
         bindings
       ) do
    with {:ok, module} <- resource_name(root) do
      project = Parser.project_declarations(sources.())
      {modules, schemas} = field_inventory(root, project, extensions, bindings)
      catalog = Types.catalog(project)

      for {name, %{section: "attributes"} = field} <-
            Enum.sort(fields_for(module, modules, schemas, MapSet.new(), :filter)),
          ResourceReferences.arithmetic_attribute?(Map.get(field, :type), catalog),
          do: symbol_item(name)
    else
      _ -> []
    end
  end

  defp behavior_field_items(root, path, groups, selected, sources, extensions, bindings) do
    arguments =
      if :arguments in groups, do: argument_items(root, path, sources, :symbol), else: []

    special = [:arguments, :belongs_to, :to_one_relationships]
    sections = Enum.map(groups -- special, &Atom.to_string/1)

    fields =
      with true <- sections != [] || :belongs_to in groups || :to_one_relationships in groups,
           {:ok, module} <- resource_name(root) do
        {modules, schemas} = field_inventory(root, sources, extensions, bindings)

        for {name, %{section: section} = field} <-
              fields_for(module, modules, schemas, MapSet.new(), :filter),
            section in sections || (:belongs_to in groups && field[:belongs_to?]) ||
              (:to_one_relationships in groups && section == "relationships" &&
                 field[:cardinality] != :many),
            do: symbol_item(name)
      else
        _ -> []
      end

    omitted =
      for value <- selected,
          name = field_name(value),
          into: MapSet.new(),
          do: symbol_item(name).label

    (arguments ++ fields)
    |> Enum.reject(&MapSet.member?(omitted, &1.label))
    |> Enum.uniq_by(& &1.label)
    |> Enum.sort_by(& &1.label)
  end

  defp validation_input_items(root, scope, groups, selected, sources, extensions, bindings) do
    project = Parser.project_declarations(sources.())
    {modules, schemas} = field_inventory(root, project, extensions, bindings)

    {callers, fallback?} =
      case scope do
        {:pipeline, name, step} ->
          callers =
            for {consumer, action} <- pipeline_callers(root, name, step, project),
                do:
                  {consumer, action.type,
                   argument_names_for_type(action.argument_fields, :untyped)}

          {callers, true}

        {:global, step} ->
          {types, callers} = global_behavior_context(root, step, project, extensions, bindings)

          callers =
            for {consumer, action} <- callers,
                do: {consumer, action.type, action.arguments}

          fallback? =
            types != [] && Enum.all?(types, &(:attributes in Behaviors.action_inputs(&1)))

          {callers, fallback?}
      end

    candidates =
      case callers do
        [] when fallback? and groups == [:action_inputs] ->
          validation_attributes(root, modules, schemas)

        callers ->
          available =
            for {consumer, type, arguments} <- callers do
              if groups == [:action_inputs] and :attributes in Behaviors.action_inputs(type),
                do: arguments ++ validation_attributes(consumer, modules, schemas),
                else: arguments
            end

          common_names(available)
      end

    omitted = MapSet.new(selected, &field_name/1)
    for name <- candidates, not MapSet.member?(omitted, name), do: symbol_item(name)
  end

  defp validation_attributes(root, modules, schemas) do
    with {:ok, module} <- resource_name(root) do
      fields = fields_for(module, modules, schemas, MapSet.new(), :filter)
      for {name, %{section: "attributes"}} <- Enum.sort(fields), do: name
    else
      _ -> []
    end
  end

  @action_attribute_options ~w(accept require_attributes allow_nil_input action_select upsert_fields)
  @write_actions ~w(create update destroy)

  def attribute_items(root, path, position, selected, sources, registered_extensions, bindings) do
    path = Enum.reject(path, &(&1.name == "dsl"))

    with {:ok, module} <- resource_name(root),
         mode when not is_nil(mode) <- attribute_list_mode(path, position) do
      {modules, schemas} = field_inventory(root, sources, registered_extensions, bindings)
      selected = MapSet.new(selected, &field_name/1)
      inventory_mode = if mode == :identity, do: :filter, else: :attributes
      sections = if mode == :identity, do: ["attributes", "calculations"], else: ["attributes"]
      fields = fields_for(module, modules, schemas, MapSet.new(), inventory_mode)

      accepted =
        if mode == :accepted,
          do: accepted_attributes(module, modules, path, fields, registered_extensions, bindings)

      for {name, field} <- Enum.sort(fields),
          field.section in sections,
          mode != :writable or field.writable?,
          mode != :accepted or name in accepted,
          not MapSet.member?(selected, name) do
        symbol_item(name)
      end
    else
      _ -> []
    end
  end

  defp accepted_attributes(
         module,
         modules,
         [%Node{name: "actions"}, action | _],
         fields,
         extensions,
         bindings
       ) do
    {actions, default_accept} = interface_action_candidates(module, modules, extensions, bindings)
    name = field_name(List.first(action.arguments))

    case Enum.find(actions, &(&1.name == name && &1.type == action.name)) do
      nil ->
        []

      action ->
        expand_listener_accept(action, default_accept, fields) -- action.arguments
    end
  end

  def relationship_hop_items(root, relationship, hops, sources, extensions, bindings) do
    with {:ok, module} <- resource_name(root) do
      {modules, schemas} = field_inventory(root, sources, extensions, bindings)
      current_name = field_name(List.first(relationship.arguments))

      if target = related_module(module, hops, modules, schemas, :expression) do
        lookup = fn resource, name ->
          case Map.get(fields_at([resource], [], modules, schemas), name) do
            %{section: "relationships", destination: destination, through_path: through} ->
              %{destination: destination, through: through}

            _ ->
              nil
          end
        end

        for {name, %{section: "relationships"}} <-
              Enum.sort(fields_for(target, modules, schemas, MapSet.new(), :expression)),
            is_nil(
              Ash.Resource.Relationships.Through.find_cycle(
                module,
                current_name,
                hops ++ [name],
                lookup
              )
            ),
            do: symbol_item(name)
      else
        []
      end
    else
      _ -> []
    end
  end

  @reactor_steps for entity <-
                       Enum.flat_map(Reactor.Dsl.sections(), & &1.entities) ++
                         Enum.map(Ash.Reactor.dsl_patches(), & &1.entity),
                     entity.name != :input,
                     do: Atom.to_string(entity.name)

  def reactor_reference_items(kind, [root | _] = path, project) do
    document_root =
      project
      |> Enum.reverse()
      |> Enum.find(root, &same_reactor_declaration?(&1, root))
      |> with_reactor_fragments(project)

    ancestors =
      if kind == "return" do
        path
      else
        path
        |> Enum.reverse()
        |> Enum.drop_while(&(&1.name not in @reactor_steps))
        |> Enum.drop(1)
        |> Enum.reverse()
      end

    scopes =
      for node <- ancestors,
          same_reactor_declaration?(node, root) or
            node.name in ["map", "matches?", "default", "group", "around", "transaction"] do
        if same_reactor_declaration?(node, root),
          do: document_root,
          else: locate_reactor_step([document_root], node) || node
      end

    names =
      case kind do
        "return" ->
          owner = List.last(scopes) || document_root

          if owner.name in ["matches?", "default"],
            do: visible_reactor_results(scopes, path),
            else: reactor_step_names(owner.children)

        "element" ->
          scopes |> visible_reactor_scopes() |> reactor_names("map")

        "input" ->
          case Enum.find(Enum.reverse(scopes), &(&1.name in ["group", "around"])) do
            nil -> reactor_names(document_root.children, "input")
            container -> reactor_names(container.children, "argument")
          end

        "result" ->
          visible_reactor_results(scopes, path)

        {:wait_for, selected} ->
          selected = Enum.map(selected, &field_name/1)
          Enum.reject(visible_reactor_results(scopes, path), &(&1 in selected))
      end

    names |> Enum.uniq() |> Enum.sort() |> Enum.map(&symbol_item/1)
  end

  defp visible_reactor_results(scopes, path) do
    current = reactor_step_names(path)

    scopes
    |> visible_reactor_scopes()
    |> Enum.flat_map(&reactor_step_names(&1.children))
    |> Enum.reject(&(&1 in current))
  end

  defp visible_reactor_scopes(scopes) do
    scopes
    |> Enum.reverse()
    |> Enum.reduce_while([], fn scope, visible ->
      if scope.name in ["group", "around"],
        do: {:halt, [scope | visible]},
        else: {:cont, [scope | visible]}
    end)
  end

  defp reactor_step_names(nodes) do
    for %Node{name: kind, arguments: [name | _]} <- List.wrap(nodes),
        kind in @reactor_steps,
        name = field_name(name),
        do: name
  end

  def reactor_input_items(target, step, root, project) do
    target = canonical_module_name(target)

    inputs =
      case Enum.find(Enum.reverse(project), fn
             %Node{name: "reactor", arguments: [name]} -> canonical_module_name(name) == target
             _ -> false
           end) do
        nil ->
          Compiled.reactor_inputs(target)

        reactor ->
          reactor = with_reactor_fragments(reactor, project)
          reactor_names(reactor.children, "input")
      end

    current =
      Enum.find_value(Enum.reverse(project), step, fn declaration ->
        if same_reactor_declaration?(declaration, root),
          do: locate_reactor_step(declaration.children, step)
      end)

    supplied =
      reactor_names(current.children, "argument") ++ reactor_names(step.children, "argument")

    inputs
    |> Enum.reject(&(&1 in supplied))
    |> Enum.sort()
    |> Enum.uniq()
    |> Enum.map(&symbol_item/1)
  end

  defp same_reactor_declaration?(left, right),
    do: left.name == right.name and left.arguments == right.arguments

  defp with_reactor_fragments(root, project) do
    fragments =
      for %Node{name: "fragment", arguments: [name, "for", "reactor"]} = fragment <- project,
          into: %{},
          do: {canonical_module_name(name), fragment}

    {children, _seen} = reactor_fragment_children(root, fragments, MapSet.new())
    %{root | children: children}
  end

  defp reactor_fragment_children(root, fragments, seen) do
    {inherited, seen} =
      root
      |> Parser.resource_fragments()
      |> Enum.flat_map_reduce(seen, fn attachment, seen ->
        name = canonical_module_name(attachment)

        case Map.fetch(fragments, name) do
          {:ok, fragment} ->
            if MapSet.member?(seen, name),
              do: {[], seen},
              else: reactor_fragment_children(fragment, fragments, MapSet.put(seen, name))

          :error ->
            {[], seen}
        end
      end)

    {List.wrap(root.children) ++ inherited, seen}
  end

  defp reactor_names(nodes, kind) do
    for %Node{name: ^kind, arguments: [name | _]} <- List.wrap(nodes),
        name = field_name(name) do
      name
    end
  end

  defp locate_reactor_step(nodes, step) do
    Enum.find_value(List.wrap(nodes), fn node ->
      if {node.name, node.line, node.column} == {step.name, step.line, step.column},
        do: node,
        else: locate_reactor_step(node.children, step)
    end)
  end

  def temporal_key_items(root, relationship, slot, project) do
    modules =
      for node <- [root | project],
          {:ok, name} <- [resource_name(node)],
          into: %{},
          do: {name, node}

    with {:ok, module} <- resource_name(root),
         target when is_binary(target) <-
           destination("relationships", Enum.drop(relationship.arguments, 1), module),
         {:ok, source} <- temporal_period(module, modules),
         {:ok, destination} <- temporal_period(target, modules) do
      temporal_key_item(slot, source, destination)
    else
      _ -> []
    end
  end

  defp temporal_key_item(_slot, nil, nil), do: []

  defp temporal_key_item(:tuple, source, destination) do
    text = "{#{temporal_key_text(source)}, #{temporal_key_text(destination)}}"
    [%{label: text, kind: 12, insertText: text}]
  end

  defp temporal_key_item(slot, source, destination) do
    text = temporal_key_text(if slot == 0, do: source, else: destination)
    [%{label: text, kind: 12, insertText: text}]
  end

  defp temporal_key_text(nil), do: "nil"
  defp temporal_key_text(name), do: symbol_item(name).label

  defp temporal_period(name, modules) do
    case Map.fetch(modules, canonical_module_name(name)) do
      {:ok, %Node{} = node} ->
        options = attached_temporal_options(node, modules, MapSet.new([name]))
        {:ok, temporal_period_name(options)}

      :error ->
        case Compiled.temporal_period(name) do
          {:ok, attribute} -> {:ok, attribute && Atom.to_string(attribute)}
          :error -> :error
        end
    end
  end

  defp temporal_period_name(options) when map_size(options) > 0,
    do: field_name(Map.get(options, :attribute, "valid_at"))

  defp temporal_period_name(_options), do: nil

  defp attached_temporal_options(node, modules, visited) do
    Enum.reduce(Parser.resource_fragments(node), source_temporal_options(node.children), fn name,
                                                                                            options ->
      Map.merge(options, fragment_temporal_options(canonical_module_name(name), modules, visited))
    end)
  end

  defp fragment_temporal_options(name, modules, visited) do
    if MapSet.member?(visited, name) do
      %{}
    else
      case Map.fetch(modules, name) do
        {:ok, fragment} ->
          attached_temporal_options(fragment, modules, MapSet.put(visited, name))

        :error ->
          case Compiled.fragment(name) do
            {:ok, config, _attachments} ->
              for key <- [:strategy, :attribute, :recorded_at],
                  {:ok, value} <- [Spark.Dsl.Extension.fetch_opt(config, [:temporal], key)],
                  into: %{} do
                {key,
                 if(is_atom(value) and not is_nil(value), do: Atom.to_string(value), else: value)}
              end

            :error ->
              %{}
          end
      end
    end
  end

  defp source_temporal_options(nodes) do
    Enum.reduce(List.wrap(nodes), %{}, fn
      %Node{name: "dsl", children: children}, options ->
        Map.merge(options, source_temporal_options(children))

      %Node{name: "temporal"} = section, options ->
        Enum.reduce(
          [:strategy, :attribute, :recorded_at],
          Map.put_new(options, :strategy, "context"),
          fn key, options ->
            case option(section, Atom.to_string(key), :absent) do
              :absent -> options
              value -> Map.put(options, key, value)
            end
          end
        )

      _, options ->
        options
    end)
  end

  def relationship_attribute_items(root, relationship, target, sources, extensions, bindings) do
    with {:ok, module} <- resource_name(root),
         {modules, schemas} <- field_inventory(root, sources, extensions, bindings),
         target when is_binary(target) <-
           relationship_attribute_target(target, relationship, module, modules, schemas) do
      target
      |> canonical_module_name()
      |> fields_for(modules, schemas, MapSet.new(), :attributes)
      |> Map.keys()
      |> Enum.sort()
      |> Enum.map(&symbol_item/1)
    else
      _ -> []
    end
  end

  def relationship_read_items(root, relationship, selection, sources, extensions, bindings) do
    project = Parser.project_declarations(sources.())

    with {:ok, module} <- resource_name(root),
         {modules, schemas} <- field_inventory(root, project, extensions, bindings),
         target when is_binary(target) <-
           relationship_attribute_target(:destination, relationship, module, modules, schemas) do
      target = canonical_module_name(target)
      {actions, _} = interface_action_candidates(target, modules, extensions, bindings)
      reads = Enum.filter(actions, &(&1.type == "read"))

      case selection do
        :actions ->
          reads |> Enum.map(& &1.name) |> Enum.uniq() |> Enum.sort() |> Enum.map(&symbol_item/1)

        input_selection ->
          declaration = relationship_declaration(Map.fetch!(modules, module), relationship)

          action = option(relationship, "read_action", option(declaration, "read_action", nil))
          through = option(relationship, "through", option(declaration, "through", nil))

          with {:ok, name} <-
                 relationship_read_action(
                   field_name(action),
                   relationship_through_path(through),
                   module,
                   modules,
                   schemas,
                   MapSet.new()
                 ),
               name = name || Enum.find_value(reads, &if(&1.primary?, do: &1.name)),
               %{inputs: inputs} <-
                 Enum.find(read_actions_for(target, modules, MapSet.new()), &(&1.name == name)) do
            relationship_read_input_items(
              input_selection,
              inputs,
              target,
              modules,
              schemas,
              project
            )
          else
            _ -> []
          end
      end
    else
      _ -> []
    end
  end

  defp relationship_through_path(through) when is_tuple(through) or is_list(through) do
    case Parser.expression_target(through) do
      {:path, [_ | _] = path} -> path
      _ -> nil
    end
  end

  defp relationship_through_path(_through), do: nil

  defp relationship_read_action(name, _path, _source, _modules, _schemas, _visited)
       when is_binary(name),
       do: {:ok, name}

  defp relationship_read_action(nil, nil, _source, _modules, _schemas, _visited),
    do: {:ok, nil}

  defp relationship_read_action(nil, path, source, modules, schemas, visited) do
    key = {source, path}
    {leading, [last]} = Enum.split(path, -1)

    with false <- MapSet.member?(visited, key),
         terminal_source when is_binary(terminal_source) <-
           related_module(source, leading, modules, schemas, :expression),
         %{section: "relationships", read_action: action, through_path: through} <-
           Map.get(fields_at([terminal_source], [], modules, schemas), last) do
      relationship_read_action(
        action,
        through,
        terminal_source,
        modules,
        schemas,
        MapSet.put(visited, key)
      )
    else
      _ -> :error
    end
  end

  defp relationship_read_input_items(
         {:arguments, selected},
         inputs,
         _target,
         _modules,
         _schemas,
         _project
       ),
       do: calculation_input_items(Map.keys(inputs), selected)

  defp relationship_read_input_items(
         {:argument_value, name, {spelling, depth}},
         inputs,
         target,
         modules,
         schemas,
         project
       ) do
    schema =
      case Map.get(inputs, name) do
        :lookup_field -> Map.get(typed_fields_at([target], [], modules, schemas), name)
        schema -> schema
      end

    case schema do
      %{type: type, constraints: constraints} ->
        type
        |> Types.finite_values(constraints, Types.catalog(project), depth)
        |> literal_items(spelling, [])

      _ ->
        []
    end
  end

  def interface_target_items(target, kind, sources, extensions, bindings) do
    {modules, schemas} = field_inventory(target, sources, extensions, bindings)

    target
    |> interface_modules(modules)
    |> Enum.map(fn module ->
      names =
        case kind do
          :actions ->
            {actions, _default_accept} =
              interface_action_candidates(module, modules, extensions, bindings)

            for action <- actions, do: action.name

          :identities ->
            Enum.map(resource_identities(module, modules), &declaration_name/1)

          :calculations ->
            for {name, %{section: "calculations"}} <-
                  fields_for(module, modules, schemas, MapSet.new(), :expression),
                do: name
        end

      Enum.reject(names, &is_nil/1)
    end)
    |> common_names()
    |> Enum.map(&symbol_item/1)
  end

  def interface_default_context(target, definition, declarations, sources, extensions, bindings) do
    {modules, _schemas} = field_inventory(target, sources, extensions, bindings)

    definition =
      Enum.find_value(declarations, &Parser.declaration_at(&1.children, definition)) || definition

    hosts = resource_contexts(target, modules)
    name = field_name(option(definition, "action", List.first(definition.arguments)))

    get? =
      option(definition, "get?", false) in ["true", true] ||
        not is_nil(option(definition, "get_by", nil)) ||
        not is_nil(option(definition, "get_by_identity", nil))

    contexts =
      for host <- hosts, {:ok, module} <- [resource_name(host)] do
        {actions, _default_accept} =
          interface_action_candidates(module, modules, extensions, bindings)

        case Enum.find(Enum.reverse(actions), &(&1.name == name)) do
          %{type: type, argument_fields: arguments} ->
            schema =
              Ash.Resource.Interface.default_option_schema(String.to_existing_atom(type), %{
                get?: get?
              })

            {schema,
             Map.filter(arguments, fn {_, argument} -> match?(%{public?: false}, argument) end)}

          nil ->
            {[], %{}}
        end
      end

    {schemas, private_arguments} = Enum.unzip(contexts)
    {hosts, common_names(schemas), private_arguments}
  end

  def interface_private_argument_items(private_arguments, {:arguments, selected}, _sources) do
    private_arguments
    |> Enum.map(&Map.keys/1)
    |> common_names()
    |> calculation_input_items(selected)
  end

  def interface_private_argument_items(
        private_arguments,
        {:argument_value, name, {spelling, depth}},
        sources
      ) do
    catalog = sources.() |> Parser.project_declarations() |> Types.catalog()

    private_arguments
    |> Enum.map(fn arguments ->
      case arguments[name] do
        %{type: type, constraints: constraints} ->
          Types.finite_values(type, constraints, catalog, depth)

        _ ->
          []
      end
    end)
    |> common_names()
    |> literal_items(spelling, [])
  end

  def interface_lookup_items(
        target,
        definition,
        selected,
        declarations,
        sources,
        extensions,
        bindings
      ) do
    {modules, schemas} = field_inventory(target, sources, extensions, bindings)

    definition =
      Enum.find_value(declarations, &Parser.declaration_at(&1.children, definition)) || definition

    selected = Enum.map(selected, &field_name/1)
    name = field_name(option(definition, "action", List.first(definition.arguments)))

    target
    |> interface_modules(modules)
    |> Enum.map(fn module ->
      {actions, _default_accept} =
        interface_action_candidates(module, modules, extensions, bindings)

      case Enum.find(Enum.reverse(actions), &(&1.name == name)) do
        %{type: type} when type in ["read", "update", "destroy"] ->
          fields = fields_for(module, modules, schemas, MapSet.new(), :filter)

          for {name, %{section: section, filterable?: filterable?}} <- fields,
              section in ["attributes", "aggregates", "calculations"],
              filterable? not in [false, "false"],
              name not in selected,
              do: name

        _ ->
          []
      end
    end)
    |> common_names()
    |> Enum.map(&symbol_item/1)
  end

  def interface_argument_items(
        target,
        kind,
        definition,
        role,
        selected,
        declarations,
        sources,
        extensions,
        bindings
      ) do
    {modules, schemas} = field_inventory(target, sources, extensions, bindings)

    definition =
      Enum.find_value(declarations, &Parser.declaration_at(&1.children, definition)) || definition

    excluded = interface_excluded_inputs(definition, selected, role)

    selected =
      for entry <- selected,
          {selected_role, name} = interface_argument_key(entry),
          role == :plain or selected_role in [:plain, role],
          do: name

    target
    |> interface_modules(modules)
    |> Enum.map(fn module ->
      case {kind, role} do
        {:actions, role} when role in [:plain, :excluded_input] or is_tuple(role) ->
          fields = fields_for(module, modules, schemas, MapSet.new(), :attributes)
          candidates = interface_action_candidates(module, modules, extensions, bindings)
          interface_action_inputs(candidates, definition, fields, module, modules, role)

        {:calculations, _} ->
          fields = fields_for(module, modules, schemas, MapSet.new(), :expression)
          interface_calculation_inputs(definition, fields, role)

        _ ->
          []
      end
    end)
    |> common_names()
    |> Enum.reject(&(&1 in selected or &1 in excluded))
    |> Enum.map(&symbol_item/1)
  end

  defp interface_modules(target, modules) do
    for host <- resource_contexts(target, modules),
        {:ok, module} <- [resource_name(host)],
        do: module
  end

  defp interface_excluded_inputs(definition, selected, role) when role in [:plain, :arg] do
    positional = Enum.map(selected, &field_name/1)

    transformed =
      for %Node{name: "custom_input", arguments: [input | _], children: children} <-
            definition.children || [],
          field_name(input) in positional,
          %Node{name: "transform"} = transform <- children || [],
          target = field_name(option(transform, "to", nil)),
          do: target

    reference_names(option(definition, "exclude_inputs", [])) ++ transformed
  end

  defp interface_excluded_inputs(_definition, _selected, _role), do: []

  defp interface_action_inputs(
         {actions, default_accept},
         definition,
         fields,
         module,
         modules,
         role
       ) do
    name = field_name(option(definition, "action", List.first(definition.arguments)))

    case Enum.find(Enum.reverse(actions), &(&1.name == name)) do
      nil ->
        []

      action ->
        attributes =
          if action.type in @write_actions,
            do: expand_listener_accept(action, default_accept, fields),
            else: []

        public_arguments =
          Enum.reject(action.arguments, &match?(%{public?: false}, action.argument_fields[&1]))

        names = public_arguments ++ attributes

        case role do
          {:transform_target, input} ->
            interface_transform_targets(definition, input, names)

          :plain when action.type in ["read", "update", "destroy"] ->
            (names ++ custom_input_names(definition)) --
              interface_filter_keys(definition, module, modules)

          _ ->
            names ++ custom_input_names(definition)
        end
    end
  end

  defp interface_filter_keys(definition, module, modules) do
    if identity = field_name(option(definition, "get_by_identity", nil)) do
      case Enum.find(resource_identities(module, modules), &(declaration_name(&1) == identity)) do
        %Node{arguments: [_, keys | _]} -> listener_field_names(keys) || []
        %{keys: keys} -> Enum.map(keys, &Atom.to_string/1)
        _ -> []
      end
    else
      listener_field_names(option(definition, "get_by", [])) || []
    end
  end

  defp resource_identities(module, modules) do
    case Map.fetch(modules, module) do
      {:ok, root} ->
        resource_declarations(
          root,
          Map.values(modules),
          "identities",
          "identity",
          &Ash.Resource.Info.identities/1
        )

      :error ->
        Compiled.identities(module)
    end
  end

  defp interface_calculation_inputs(definition, fields, role) do
    name = field_name(option(definition, "calculation", List.first(definition.arguments)))

    case fields[name] do
      %{section: "calculations", arguments: arguments} ->
        case role do
          {:transform_target, input} ->
            interface_transform_targets(definition, input, arguments)

          :arg ->
            arguments

          :excluded_input ->
            arguments ++ custom_input_names(definition)

          :ref ->
            Map.keys(fields)

          :plain ->
            ["_record" | Map.keys(fields) ++ arguments ++ custom_input_names(definition)]
        end

      _ ->
        []
    end
  end

  defp interface_transform_targets(definition, input, native_inputs) do
    custom_inputs =
      for %Node{name: "custom_input", arguments: [name | _], children: children} <-
            definition.children || [] do
        transform = Enum.find(List.wrap(children), &(&1.name == "transform"))
        target = if transform, do: option(transform, "to", name), else: name
        {field_name(name), field_name(target) || field_name(name)}
      end

    custom_inputs
    |> Ash.Resource.Interface.CustomInput.transform_target_scopes(native_inputs)
    |> List.keyfind(field_name(input), 0)
    |> case do
      {_, targets} -> MapSet.to_list(targets)
      nil -> native_inputs
    end
  end

  defp custom_input_names(definition) do
    for %Node{name: "custom_input", arguments: [value | _]} <- definition.children || [],
        name = field_name(value),
        do: name
  end

  defp interface_argument_key({:tuple, [tag, value | _]}) do
    case field_name(tag) do
      "optional" -> interface_argument_key(value)
      "arg" -> {:arg, field_name(value)}
      "ref" -> {:ref, field_name(value)}
      _ -> {:plain, nil}
    end
  end

  defp interface_argument_key(value), do: {:plain, field_name(value)}

  defp interface_action_candidates(module, modules, extensions, bindings) do
    embedded? =
      case Map.fetch(modules, module) do
        {:ok, node} ->
          Declarations.completion_data_layer(node, Map.values(modules), extensions, bindings) ==
            :embedded

        :error ->
          false
      end

    action_candidates(module, modules, embedded?)
  end

  def listener_action_items(root, listener, key, sources, extensions, bindings) do
    {listener, target, resources, _, _} =
      listener_context(root, listener, sources, extensions, bindings)

    batch? = option(listener, "batch?", false) in [true, "true"]

    names =
      for {_, actions, _} <- resources,
          name <- listener_action_option_names(actions, key, target, batch?),
          uniq: true,
          do: name

    names |> Enum.sort() |> Enum.map(&symbol_item/1)
  end

  def listener_action_types(root, listener, sources, extensions, bindings) do
    {_, target, resources, _, _} =
      listener_context(root, listener, sources, extensions, bindings)

    for {_, actions, _} <- resources,
        %{type: type} <- [Enum.find(actions, &(&1.name == target))],
        uniq: true,
        do: type
  end

  defp listener_context(root, listener, sources, extensions, bindings) do
    with {:ok, module} <- resource_name(root) do
      {modules, schemas} = field_inventory(root, sources, extensions, bindings)
      listener = Parser.declaration_at(Map.fetch!(modules, module).children, listener) || listener
      target = listener |> option("action", Enum.at(listener.arguments, 1)) |> field_name()

      resources =
        for consumer <- resource_contexts(root, modules),
            {:ok, resource} <- [resource_name(consumer)],
            {actions, default_accept} =
              interface_action_candidates(resource, modules, extensions, bindings),
            do: {resource, actions, default_accept}

      {listener, target, resources, modules, schemas}
    else
      _ -> {listener, nil, [], %{}, %{}}
    end
  end

  defp resource_contexts(
         %Node{name: "fragment", arguments: [_, "for", "resource"]} = root,
         modules
       ) do
    case resource_consumers(root, Map.values(modules)) do
      [] -> [root]
      consumers -> Enum.sort_by(consumers, & &1.arguments)
    end
  end

  defp resource_contexts(root, _modules), do: [root]

  defp listener_action_option_names(actions, "action", _target, _batch?) do
    for action <- actions,
        action.type in ["action", "create", "update", "destroy"],
        do: action.name
  end

  defp listener_action_option_names(actions, "read_action", target, _batch?) do
    case Enum.find(actions, &(&1.name == target)) do
      %{type: type} when type not in ["update", "destroy"] -> []
      _ -> for action <- actions, action.type == "read", do: action.name
    end
  end

  defp listener_action_option_names(actions, "argument", target, batch?) do
    case Enum.find(actions, &(&1.name == target and &1.type == "action")) do
      nil -> []
      action when batch? -> action.array_arguments
      action -> action.arguments
    end
  end

  def listener_mapping_names(root, listener, key, sources, extensions, bindings) do
    {listener, target, resources, modules, schemas} =
      listener_context(root, listener, sources, extensions, bindings)

    lookup = listener |> option("read_action", nil) |> field_name()

    names =
      for {resource, actions, default_accept} <- resources do
        action = Enum.find(actions, &(&1.name == target))

        case {key, action} do
          {"inputs", %{type: type, arguments: arguments}} when type in @write_actions ->
            fields = fields_for(resource, modules, schemas, MapSet.new(), :attributes)
            arguments ++ expand_listener_accept(action, default_accept, fields)

          {"get_by", %{type: type}} when type in ["update", "destroy"] ->
            resource |> fields_for(modules, schemas, MapSet.new(), :attributes) |> Map.keys()

          {"args", %{type: type}} when type in ["update", "destroy"] ->
            listener_lookup_arguments(actions, lookup)

          _ ->
            []
        end
      end

    common_names(names)
  end

  defp listener_lookup_arguments(actions, lookup) do
    case listener_lookup_action(actions, lookup) do
      nil -> []
      read -> read.arguments
    end
  end

  defp listener_lookup_action(actions, lookup) do
    Enum.find(
      actions,
      &(&1.type == "read" and if(lookup, do: &1.name == lookup, else: &1.primary?))
    )
  end

  def emitter_result_fields(root, action, project, extensions, bindings) do
    action = complete_declaration(root, action, project)

    returns =
      action.arguments
      |> Enum.reject(&match?({:option, _, _}, &1))
      |> Enum.at(1)

    returns = option(action, "returns", returns)
    fields = Types.result_fields(returns, Types.declaration_constraints(action), project)

    if fields == %{} do
      with {:ok, resource} <- resource_name(returns),
           %{name: "resource"} = node <-
             Enum.find(project, &(resource_name(&1) == {:ok, resource})),
           :embedded <- Declarations.completion_data_layer(node, project, extensions, bindings) do
        {modules, schemas} = field_inventory(root, project, extensions, bindings)
        fields_for(resource, modules, schemas, MapSet.new(), :attributes)
      else
        _ -> fields
      end
    else
      fields
    end
  end

  def emitter_mapping_references(root, action, :result_field, name, project, extensions, bindings) do
    fields = emitter_result_fields(root, action, project, extensions, bindings)

    if field = Map.get(fields, name), do: [{nil, "result field", field}], else: []
  end

  def emitter_mapping_references(root, action, kind, name, project, extensions, bindings) do
    {modules, schemas} = field_inventory(root, project, extensions, bindings)

    for consumer <- resource_contexts(root, modules),
        {:ok, resource} <- [resource_name(consumer)],
        reference <- [
          if kind == :argument do
            case List.keyfind(argument_fields(action), name, 0) do
              {^name, field} -> {:argument, field}
              nil -> nil
            end
          else
            attribute_reference(resource, name, modules, schemas)
          end
        ],
        {kind, field} <- [reference] do
      {resource, kind, field}
    end
  end

  def listener_mapping_references(root, listener, option, name, project, extensions, bindings) do
    {listener, target, resources, modules, schemas} =
      listener_context(root, listener, project, extensions, bindings)

    lookup = listener |> option("read_action", nil) |> field_name()

    for {resource, actions, default_accept} <- resources,
        action = Enum.find(actions, &(&1.name == target)),
        {kind, field} <- [
          listener_mapping_reference(
            option,
            action,
            {resource, name, modules, schemas},
            actions,
            lookup,
            default_accept
          )
        ] do
      {resource, kind, field}
    end
  end

  defp listener_mapping_reference(
         "inputs",
         %{type: type} = action,
         {resource, name, modules, schemas} = context,
         _actions,
         _lookup,
         default_accept
       )
       when type in @write_actions do
    action_argument_reference(action, context) ||
      with fields = fields_for(resource, modules, schemas, MapSet.new(), :attributes),
           true <- name in expand_listener_accept(action, default_accept, fields),
           %{type: _} = field <- Map.get(fields, name) do
        {:attribute, field}
      else
        _ -> nil
      end
  end

  defp listener_mapping_reference("args", %{type: type}, context, actions, lookup, _accept)
       when type in ["update", "destroy"],
       do: action_argument_reference(listener_lookup_action(actions, lookup), context)

  defp listener_mapping_reference(
         "get_by",
         %{type: type},
         {resource, name, modules, schemas},
         _actions,
         _lookup,
         _accept
       )
       when type in ["update", "destroy"],
       do: attribute_reference(resource, name, modules, schemas)

  defp listener_mapping_reference(_option, _action, _context, _actions, _lookup, _accept),
    do: nil

  defp action_argument_reference(nil, _context), do: nil

  defp action_argument_reference(action, {resource, name, modules, schemas}) do
    case Map.get(action.argument_fields, name) do
      :lookup_field ->
        if field =
             Map.get(fields_for(resource, modules, schemas, MapSet.new(), :expression), name),
           do: {:argument, field}

      nil ->
        nil

      field ->
        {:argument, field}
    end
  end

  defp attribute_reference(resource, name, modules, schemas) do
    if field = Map.get(fields_for(resource, modules, schemas, MapSet.new(), :attributes), name),
      do: {:attribute, field}
  end

  def publication_actions(root, type, selected, sources, extensions, bindings) do
    types = if type, do: [type], else: ["read", "create", "update", "destroy"]
    action_name_items(root, types, selected, sources, extensions, bindings)
  end

  defp related_change_actions(root, relationship, type, sources, extensions, bindings) do
    with {:ok, module} <- resource_name(root) do
      {modules, schemas} = field_inventory(root, sources, extensions, bindings)

      destination = related_module(module, [relationship], modules, schemas, :expression)
      typed_action_items(destination, type, modules, extensions, bindings)
    else
      _ -> []
    end
  end

  defp typed_action_items(nil, _type, _modules, _extensions, _bindings), do: []

  defp typed_action_items(resource, type, modules, extensions, bindings) do
    {actions, _default_accept} =
      interface_action_candidates(resource, modules, extensions, bindings)

    for action <- Enum.sort_by(actions, & &1.name),
        action.type == type,
        uniq: true,
        do: symbol_item(action.name)
  end

  defp action_name_items(root, types, selected, sources, extensions, bindings) do
    with {:ok, module} <- resource_name(root) do
      {modules, _schemas} = field_inventory(root, sources, extensions, bindings)

      {actions, _default_accept} =
        interface_action_candidates(module, modules, extensions, bindings)

      for action <- Enum.sort_by(actions, & &1.name),
          types == :all or action.type in types,
          action.name not in selected,
          uniq: true,
          do: symbol_item(action.name)
    else
      _ -> []
    end
  end

  defp validation_action_items(
         %Node{name: "fragment"} = root,
         selected,
         sources,
         extensions,
         bindings
       ) do
    with {:ok, fragment} <- resource_name(root) do
      {modules, _schemas} = field_inventory(root, sources, extensions, bindings)

      consumers =
        for {module, %Node{name: "resource"} = node} <- modules,
            attaches_fragment?(node, fragment, modules, MapSet.new()),
            do: module

      names =
        for module <- [fragment | consumers],
            {actions, _} = interface_action_candidates(module, modules, extensions, bindings),
            action <- actions,
            action.name not in selected,
            uniq: true,
            do: action.name

      names |> Enum.sort() |> Enum.map(&symbol_item/1)
    else
      _ -> []
    end
  end

  defp validation_action_items(root, selected, sources, extensions, bindings),
    do: action_name_items(root, :all, selected, sources, extensions, bindings)

  defp attaches_fragment?(node, fragment, modules, seen) do
    attached_fragment?(Parser.resource_fragments(node), fragment, modules, seen)
  end

  defp attached_fragment?(attachments, fragment, modules, seen) do
    Enum.any?(attachments, fn name ->
      name = canonical_module_name(name)

      name == fragment ||
        (not MapSet.member?(seen, name) &&
           attached_fragment?(
             fragment_attachments(name, modules),
             fragment,
             modules,
             MapSet.put(seen, name)
           ))
    end)
  end

  defp fragment_attachments(name, modules) do
    case Map.fetch(modules, name) do
      {:ok, node} ->
        Parser.resource_fragments(node)

      :error ->
        case Compiled.fragment(name) do
          {:ok, _config, attachments} -> attachments
          :error -> []
        end
    end
  end

  defp action_candidates(module, modules, embedded?) do
    {sections, _visited} = listener_action_sections(module, modules, MapSet.new())
    actions = Enum.flat_map(sections, & &1.actions)
    defaults = last_listener_option(sections, :defaults) || default_actions(actions, embedded?)

    default_accept =
      last_listener_option(sections, :default_accept) || if(embedded?, do: ["*"], else: [])

    generated =
      for {type, accept} <- defaults do
        accept = if type == "destroy", do: [], else: accept

        %{
          name: type,
          type: type,
          primary?: !Enum.any?(actions, &(&1.type == type and &1.primary?)),
          arguments: [],
          argument_fields: %{},
          array_arguments: [],
          accept: accept,
          reject: [],
          upsert?: false,
          skip_global_validations?: false
        }
      end

    {generated ++ actions, default_accept}
  end

  defp default_actions(actions, true) do
    names = MapSet.new(actions, & &1.name)

    for {type, accept} <- [{"create", ["*"]}, {"read", []}, {"update", ["*"]}, {"destroy", []}],
        not MapSet.member?(names, type),
        do: {type, accept}
  end

  defp default_actions(_actions, false), do: []

  defp last_listener_option(sections, key),
    do: Enum.find_value(Enum.reverse(sections), &Map.fetch!(&1, key))

  defp listener_action_sections(module, modules, visited) do
    if MapSet.member?(visited, module) do
      {[], visited}
    else
      visited = MapSet.put(visited, module)

      {sections, attachments} =
        case Map.fetch(modules, module) do
          {:ok, node} ->
            {section_actions(node.children || []), Parser.resource_fragments(node)}

          :error ->
            case Compiled.fragment(module) do
              {:ok, config, attachments} ->
                {[Compiled.action_section(config)], attachments}

              :error ->
                {List.wrap(Compiled.action_section(module)), []}
            end
        end

      {inherited, visited} =
        Enum.flat_map_reduce(attachments, visited, fn fragment, visited ->
          listener_action_sections(canonical_module_name(fragment), modules, visited)
        end)

      {sections ++ inherited, visited}
    end
  end

  defp section_actions(nodes) do
    Enum.flat_map(nodes, fn
      %Node{name: "dsl", children: children} ->
        section_actions(children || [])

      %Node{name: "actions", children: children} = section ->
        [
          %{
            defaults: listener_defaults(option(section, "defaults", nil)),
            default_accept: listener_field_names(option(section, "default_accept", nil)),
            actions:
              for action <- children || [], action.name in @actions do
                fields = argument_fields(action)

                %{
                  name: field_name(List.first(action.arguments)),
                  type: action.name,
                  primary?: option(action, "primary?", false) in [true, "true"],
                  arguments: argument_names_for_type(fields, :untyped),
                  argument_fields: Map.new(fields),
                  array_arguments: array_argument_names(fields),
                  upsert?: option(action, "upsert?", false) in [true, "true"],
                  skip_global_validations?:
                    option(action, "skip_global_validations?", false) in [true, "true"],
                  accept: listener_accept(action),
                  reject: listener_field_names(option(action, "reject", []))
                }
              end
          }
        ]

      _ ->
        []
    end)
  end

  defp array_argument_names(fields) do
    for {name, %{type: {:tuple, [tag, _]}}} <- fields,
        field_name(tag) == "array",
        do: name
  end

  defp listener_defaults(nil), do: nil

  defp listener_defaults(entries) do
    Enum.flat_map(List.wrap(entries), fn
      {:option, name, accept} when is_binary(name) -> [{name, listener_field_names(accept)}]
      entry -> if name = field_name(entry), do: [{name, nil}], else: []
    end)
  end

  defp listener_accept(%Node{name: "destroy"} = action) do
    if option(action, "soft?", false) in [true, "true"],
      do: listener_field_names(option(action, "accept", nil)),
      else: []
  end

  defp listener_accept(action), do: listener_field_names(option(action, "accept", nil))

  defp listener_field_names(nil), do: nil
  defp listener_field_names(value), do: Enum.map(List.wrap(value), &field_name/1)

  defp expand_listener_accept(%{accept: accept, reject: reject}, default_accept, fields) do
    expanded =
      Enum.flat_map(accept || default_accept, fn
        "*" ->
          for {name, %{public?: true, writable?: true}} <- fields, do: name

        name ->
          if Map.has_key?(fields, name), do: [name], else: []
      end)

    expanded -- (reject || [])
  end

  defp relationship_attribute_target(:source, _relationship, module, _modules, _schemas),
    do: module

  defp relationship_attribute_target(:destination, relationship, module, _modules, _schemas),
    do: destination("relationships", Enum.drop(relationship.arguments, 1), module)

  defp relationship_attribute_target(:join, relationship, module, modules, schemas) do
    declaration = relationship_declaration(Map.fetch!(modules, module), relationship)

    join =
      option(relationship, "join_relationship", option(declaration, "join_relationship", nil))
      |> field_name()

    through = option(relationship, "through", option(declaration, "through", nil))

    (join && related_module(module, [join], modules, schemas, :expression)) ||
      destination("relationships", [through], module)
  end

  defp relationship_declaration(%Node{children: children}, relationship) do
    children
    |> List.wrap()
    |> Enum.flat_map(fn
      %Node{name: "dsl", children: children} -> List.wrap(children)
      node -> [node]
    end)
    |> Enum.find_value(relationship, fn
      %Node{name: "relationships", children: children} ->
        Enum.find(List.wrap(children), fn node ->
          node.name == relationship.name &&
            List.first(node.arguments) == List.first(relationship.arguments)
        end)

      _ ->
        nil
    end)
  end

  def pipeline_items(root, project, selected) do
    selected = MapSet.new(selected, &field_name/1)

    root
    |> Ash.SparkFile.Pipelines.names(project)
    |> Enum.reject(&MapSet.member?(selected, &1))
    |> Enum.map(&symbol_item/1)
  end

  def identity_items(root, project) do
    root
    |> declaration_names(project, "identities", "identity", &Ash.Resource.Info.identities/1)
    |> Enum.map(&symbol_item/1)
  end

  def domain_policy_resources(root, sources, extensions, bindings) do
    project = Parser.project_declarations(sources.())

    fragments =
      for %Node{name: "fragment", arguments: [name, "for", "domain"]} = fragment <- [
            root | project
          ],
          into: %{},
          do: {canonical_module_name(name), fragment}

    hosts = domain_policy_hosts(root, project, fragments)
    domains = MapSet.new(hosts, fn %{arguments: [name]} -> canonical_module_name(name) end)

    declared =
      Enum.flat_map(hosts, fn host ->
        registrations = section_declarations(host.children, "resources", "resource")

        inherited =
          Enum.flat_map(Parser.resource_fragments(host), fn fragment ->
            fragment_declarations(
              fragment,
              fragments,
              MapSet.new(),
              "resources",
              "resource",
              &Ash.Domain.Info.resource_references/1,
              Ash.Domain
            )
          end)

        Enum.flat_map(registrations ++ inherited, fn
          %Node{arguments: [name | _]} when is_binary(name) -> [canonical_module_name(name)]
          %{resource: module} -> [inspect(module)]
          _ -> []
        end)
      end)

    inferred =
      for %Node{name: "resource", arguments: [name]} = resource <- project,
          domain = inferred_domain(resource.children),
          MapSet.member?(domains, domain),
          Declarations.completion_data_layer(resource, project, extensions, bindings) != :embedded,
          do: canonical_module_name(name)

    Enum.uniq(declared ++ inferred)
  end

  defp domain_policy_hosts(%Node{name: "domain", arguments: [name]} = root, project, _fragments) do
    [
      root
      | Enum.filter(project, fn
          %Node{name: "domain", arguments: [target]} ->
            canonical_module_name(target) == canonical_module_name(name)

          _ ->
            false
        end)
    ]
  end

  defp domain_policy_hosts(%Node{arguments: [name, "for", "domain"]}, project, fragments) do
    for %Node{name: "domain"} = domain <- project,
        domain_has_fragment?(
          Parser.resource_fragments(domain),
          canonical_module_name(name),
          fragments,
          MapSet.new()
        ),
        do: domain
  end

  defp domain_has_fragment?(attachments, target, fragments, seen) do
    Enum.any?(attachments, fn name ->
      name = canonical_module_name(name)

      cond do
        name == target ->
          true

        MapSet.member?(seen, name) ->
          false

        fragment = fragments[name] ->
          domain_has_fragment?(
            Parser.resource_fragments(fragment),
            target,
            fragments,
            MapSet.put(seen, name)
          )

        true ->
          case Compiled.fragment(name, Ash.Domain) do
            {:ok, _config, children} ->
              domain_has_fragment?(children, target, fragments, MapSet.put(seen, name))

            :error ->
              false
          end
      end
    end)
  end

  defp inferred_domain(children) do
    Enum.find_value(children || [], fn
      %Node{name: "domain", arguments: [name]} -> canonical_module_name(name)
      %Node{name: "dsl", children: children} -> inferred_domain(children)
      _ -> nil
    end)
  end

  defp declaration_names(root, project, section, entity, compiled) do
    root
    |> resource_declarations(project, section, entity, compiled)
    |> Enum.map(&declaration_name/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp declaration_name(%Node{arguments: [name | _]}), do: field_name(name)
  defp declaration_name(%{name: name}), do: Atom.to_string(name)

  defp resource_declarations(root, project, section, entity, compiled) do
    fragments =
      for %Node{name: "fragment", arguments: [name, "for", "resource"]} = fragment <- project,
          into: %{},
          do: {canonical_module_name(name), fragment}

    roots =
      [root | Enum.filter(project, &(&1.arguments == root.arguments && &1.name == root.name))]

    inherited =
      roots
      |> Enum.flat_map(&Parser.resource_fragments/1)
      |> Enum.flat_map(
        &fragment_declarations(&1, fragments, MapSet.new(), section, entity, compiled)
      )

    Enum.flat_map(roots, &section_declarations(&1.children, section, entity)) ++ inherited
  end

  defp fragment_declarations(
         name,
         fragments,
         seen,
         section,
         entity,
         compiled,
         host \\ Ash.Resource
       ) do
    name = canonical_module_name(name)

    if MapSet.member?(seen, name) do
      []
    else
      seen = MapSet.put(seen, name)

      {declarations, attachments} =
        case Map.fetch(fragments, name) do
          {:ok, fragment} ->
            {section_declarations(fragment.children, section, entity),
             Parser.resource_fragments(fragment)}

          :error ->
            case Compiled.fragment(name, host) do
              {:ok, config, attachments} ->
                {compiled.(config), attachments}

              :error ->
                {[], []}
            end
        end

      declarations ++
        Enum.flat_map(
          attachments,
          &fragment_declarations(&1, fragments, seen, section, entity, compiled, host)
        )
    end
  end

  defp section_declarations(nodes, section, entity) do
    Enum.flat_map(nodes || [], fn
      %Node{name: "dsl", children: children} ->
        section_declarations(children, section, entity)

      %Node{name: ^section, children: declarations} ->
        for %Node{name: name} = declaration <- declarations || [],
            name == entity or entity == :all,
            do: declaration

      _ ->
        []
    end)
  end

  defp symbol_item("*"), do: %{label: ":*", kind: 5, insertText: ":*"}

  defp symbol_item(name) do
    symbol = if Identifier.field?(name), do: ":" <> name, else: ":" <> Jason.encode!(name)
    %{label: symbol, kind: 5, insertText: symbol}
  end

  def attribute_list_mode(
        [%Node{name: "actions"}, %Node{name: "default_accept"}],
        {:argument, 0}
      ),
      do: :writable

  def attribute_list_mode(
        [%Node{name: "actions"}, %Node{name: "defaults"}],
        :default_action_inputs
      ),
      do: :writable

  def attribute_list_mode([%Node{name: "identities"}, %Node{name: "identity"}], {:argument, 1}),
    do: :identity

  def attribute_list_mode(
        [%Node{name: "actions"}, %Node{name: action}],
        {:option, key}
      )
      when action in @write_actions and key in @action_attribute_options,
      do: action_attribute_mode(action, key)

  def attribute_list_mode(
        [%Node{name: "actions"}, %Node{name: action}, %Node{name: key}],
        {:argument, 0}
      )
      when action in @write_actions and key in @action_attribute_options,
      do: action_attribute_mode(action, key)

  def attribute_list_mode(
        [%Node{name: "multitenancy"}, %Node{name: "attribute"}],
        {:argument, 0}
      ),
      do: :attributes

  def attribute_list_mode([%Node{name: "multitenancy"}], {:option, "attribute"}),
    do: :attributes

  def attribute_list_mode(_path, _position), do: nil

  defp action_attribute_mode(_action, name)
       when name in ["require_attributes", "allow_nil_input"],
       do: :accepted

  defp action_attribute_mode(_action, "accept"), do: :writable
  defp action_attribute_mode("create", "upsert_fields"), do: :attributes
  defp action_attribute_mode(_action, "upsert_fields"), do: nil
  defp action_attribute_mode(_action, _option), do: :attributes

  defp field_items(
         root,
         path,
         segments,
         sources,
         registered_extensions,
         bindings,
         upsert?,
         compiled_names
       ) do
    with {:ok, module} <- resource_name(root),
         {:ok, segments} <- expression_scope(path, segments),
         {modules, schemas} = field_inventory(root, sources, registered_extensions, bindings),
         mode = expression_mode(root, path, sources, registered_extensions, bindings),
         [target | _] = scope <- resource_stack_at([module], segments, modules, schemas, mode) do
      fields = expression_field_items(fields_for(target, modules, schemas, MapSet.new(), mode))

      layer_functions =
        data_layer_functions(target, modules, registered_extensions, bindings, compiled_names)

      local_call? = Enum.all?(segments, &(&1 == :parent or match?({:enter, _}, &1)))
      upsert_call? = upsert? and local_call? and :parent not in segments

      fields ++
        parent_functions(scope, local_call?) ++
        expression_functions(upsert_call?, layer_functions, local_call?)
    else
      _ -> []
    end
  end

  def expression_function_hover(
        root,
        path,
        scope,
        relationships,
        name,
        sources,
        extensions,
        bindings,
        compiled_names
      ) do
    project = Parser.project_declarations(sources.())

    with {:ok, [target | _] = stack, modules, _schemas} <-
           expression_call_scope(
             root,
             path,
             scope,
             relationships,
             project,
             extensions,
             bindings,
             expression_mode(root, path, project, extensions, bindings)
           ) do
      layer_functions =
        data_layer_functions(target, modules, extensions, bindings, compiled_names)

      local_call? = relationships == []

      (parent_functions(stack, local_call?) ++
         expression_functions(
           upsert_condition?(path) and local_call?,
           layer_functions,
           local_call?
         ))
      |> Enum.filter(&(&1.label == name))
    else
      _ -> []
    end
  end

  defp expression_argument_items(
         root,
         path,
         scope,
         {name, relationships, index, arguments, field_path, fallback},
         sources,
         extensions,
         bindings,
         compiled_names
       ) do
    project = Parser.project_declarations(sources.())
    mode = expression_mode(root, path, project, extensions, bindings)

    with {:ok, stack, modules, schemas} <-
           expression_call_scope(
             root,
             path,
             scope,
             relationships,
             project,
             extensions,
             bindings,
             mode
           ) do
      target = List.first(stack)

      layer_functions =
        if target,
          do: data_layer_functions(target, modules, extensions, bindings, compiled_names),
          else: []

      case expression_signatures(name, layer_functions) do
        signatures when not is_nil(signatures) and not is_nil(target) ->
          catalog = Types.catalog(project)

          inventory = %{
            modules: modules,
            schemas: schemas,
            catalog: catalog,
            functions: &data_layer_functions(&1, modules, extensions, bindings, compiled_names)
          }

          caller_arguments = fn ->
            input_fields_for_expression(root, path, project, extensions, bindings, inventory)
          end

          type_groups =
            expression_argument_type_groups(
              signatures,
              index,
              arguments,
              stack,
              inventory,
              caller_arguments
            )

          common_expression_items(type_groups, fn types ->
            case expression_keyword_items(types, field_path) do
              {:ok, items} ->
                items

              {:value, {:argument, spelling}, types, _literals} ->
                expression_input_items(
                  root,
                  path,
                  sources,
                  spelling,
                  extensions,
                  bindings,
                  {types, catalog, modules, schemas}
                )

              {:value, {:field_reference, purpose, relative_path}, types, _literals} ->
                stack
                |> typed_fields_at(relative_path, modules, schemas, mode)
                |> typed_reference_items(purpose, types, catalog)

              {:value, :symbol, _types, literals} ->
                literals

              {:value, relative_path, types, literals} ->
                fields =
                  stack
                  |> typed_fields_at(relative_path, modules, schemas, mode)
                  |> filter_argument_fields(types, catalog)
                  |> expression_field_items()

                literals ++ fields

              :unknown when is_list(fallback) ->
                items(
                  root,
                  path,
                  scope ++ fallback,
                  sources,
                  extensions,
                  bindings,
                  compiled_names
                )

              :unknown ->
                []

              :positional when is_tuple(field_path) and elem(field_path, 0) == :argument ->
                {:argument, spelling} = field_path

                expression_input_items(
                  root,
                  path,
                  sources,
                  spelling,
                  extensions,
                  bindings,
                  {types, catalog, modules, schemas}
                )

              :positional when is_tuple(field_path) and elem(field_path, 0) == :field_reference ->
                {:field_reference, purpose, relative_path} = field_path

                stack
                |> typed_fields_at(relative_path, modules, schemas, mode)
                |> typed_reference_items(purpose, types, catalog)

              :positional ->
                literals = expression_argument_literals(types, field_path)

                if field_path == :symbol do
                  literals
                else
                  fields =
                    stack
                    |> typed_fields_at(field_path, modules, schemas, mode)
                    |> filter_argument_fields(types, catalog)
                    |> expression_field_items()

                  functions =
                    if field_path == [] do
                      parent_functions(stack, true) ++
                        expression_functions(upsert_condition?(path), layer_functions, true)
                    else
                      []
                    end

                  # A resource calculation of the same name takes a keyword-list
                  # argument, even when the expression function also exists.
                  keys =
                    calculation_argument_keys(
                      name,
                      field_path,
                      arguments,
                      target,
                      modules,
                      schemas
                    )

                  expression_keyword_keys(types, []) ++ keys ++ literals ++ fields ++ functions
                end
            end
          end)

        _ when is_list(fallback) ->
          items(root, path, scope ++ fallback, sources, extensions, bindings, compiled_names)

        _ ->
          []
      end
    else
      _ -> []
    end
  end

  defp expression_call_scope(
         root,
         path,
         scope,
         relationships,
         project,
         extensions,
         bindings,
         mode
       ) do
    with {:ok, module} <- resource_name(root),
         {:ok, expression_scope} <- expression_scope(path, scope) do
      {modules, schemas} = field_inventory(root, project, extensions, bindings)

      # Dotted calls rebase the current resource without adding a query parent.
      stack =
        resource_stack_at(
          [module],
          expression_scope ++ relationships,
          modules,
          schemas,
          mode
        )

      {:ok, stack, modules, schemas}
    end
  end

  defp expression_signatures(name, layer_functions) do
    custom = Ash.Filter.custom_expression_module(name)
    builtin = Enum.find(Ash.Filter.builtin_functions(), &(Atom.to_string(&1.name()) == name))

    ordinary =
      if builtin,
        do: Ash.Query.Function.argument_signatures(builtin),
        else: data_layer_signatures(name, layer_functions)

    case {custom, ordinary} do
      {nil, nil} -> nil
      {_, :var_args} -> :var_args
      {nil, ordinary} -> ordinary
      {custom, ordinary} -> custom.arguments() ++ List.wrap(ordinary)
    end
  end

  defp data_layer_signatures(name, layer_functions) do
    case layer_function_module(name, layer_functions) do
      module when not is_nil(module) ->
        Ash.Query.Function.argument_signatures(module)

      nil ->
        if Enum.any?(layer_functions, &(&1["name"] == name)), do: :var_args
    end
  end

  defp layer_function_module(name, functions) do
    with %{"module" => module} <- Enum.find(functions, &(&1["name"] == name)),
         module when not is_nil(module) <- Aliases.compiled_module(module),
         true <- Code.ensure_loaded?(module) and function_exported?(module, :args, 0) do
      module
    else
      _ -> nil
    end
  end

  defp calculation_argument_keys(name, [], [argument], target, modules, schemas) do
    if Parser.cursor_placeholder?(argument) do
      target
      |> fields_for(modules, schemas, MapSet.new(), :expression)
      |> Map.get(name)
      |> case do
        %{section: "calculations", arguments: arguments} -> calculation_input_items(arguments, [])
        _ -> []
      end
    else
      []
    end
  end

  defp calculation_argument_keys(_name, _path, _arguments, _target, _modules, _schemas), do: []

  defp input_fields_for_expression(root, path, project, extensions, bindings, inventory) do
    sources =
      case path do
        [%Node{name: "changes"}, %Node{name: "change"} = step | _] ->
          {_types, callers} = global_behavior_context(root, step, project, extensions, bindings)
          Enum.map(callers, fn {consumer, action} -> {consumer, action.argument_fields} end)

        [
          %Node{name: "pipelines"},
          %Node{name: "pipeline", arguments: [name]} = pipeline,
          step | _
        ] ->
          root
          |> effective_pipeline_callers(field_name(name), pipeline, step, project)
          |> Enum.map(fn {consumer, action} -> {consumer, action.argument_fields} end)

        _ ->
          arguments = lexical_argument_fields(root, path, project)

          for consumer <- resource_consumers(root, project),
              do: {consumer, arguments}
      end

    for {consumer, fields} <- sources,
        uniq: true,
        do: resource_argument_fields(fields, consumer, inventory.modules, inventory.schemas)
  end

  defp expression_argument_type_groups(
         :var_args,
         _index,
         _arguments,
         _stack,
         _inventory,
         _inputs
       ),
       do: [:var_args]

  defp expression_argument_type_groups(
         signatures,
         index,
         arguments,
         stack,
         inventory,
         input_fields
       ) do
    earlier_inputs? =
      arguments
      |> List.delete_at(index)
      |> references_expression_input?()

    inputs = if earlier_inputs?, do: input_fields.(), else: []

    case inputs do
      [] ->
        [
          expression_argument_types(
            signatures,
            index,
            arguments,
            stack,
            Map.put(inventory, :inputs, %{})
          )
        ]

      callers ->
        for fields <- callers, uniq: true do
          expression_argument_types(
            signatures,
            index,
            arguments,
            stack,
            Map.put(inventory, :inputs, fields)
          )
        end
    end
  end

  defp common_expression_items([first | rest], render) do
    Enum.reduce(rest, render.(first), fn types, items ->
      allowed = MapSet.new(render.(types), &{&1.kind, &1.label, &1.insertText})
      Enum.filter(items, &MapSet.member?(allowed, {&1.kind, &1.label, &1.insertText}))
    end)
  end

  defp references_expression_input?({:reference, ["arg", _]}), do: true
  defp references_expression_input?({:call, "arg", [_]}), do: true

  defp references_expression_input?(values) when is_list(values),
    do: Enum.any?(values, &references_expression_input?/1)

  defp references_expression_input?(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> references_expression_input?()

  defp references_expression_input?(_value), do: false

  defp expression_argument_types(signatures, index, arguments, stack, inventory) do
    known =
      for {argument, position} <- Enum.with_index(arguments),
          index != position,
          {:ok, value} <- [known_expression_argument(argument, stack, inventory)],
          do: {position, value}

    for signature <- signatures,
        length(signature) >= length(arguments),
        Enum.all?(known, fn {position, value} ->
          type = Enum.at(signature, position)

          Ash.Query.Function.try_cast_arguments([type], [value], validate_expression_types?: true)
        end),
        uniq: true,
        do: Enum.at(signature, index)
  end

  defp typed_reference_items(fields, purpose, types, catalog) do
    sections = reference_field_sections(purpose)
    fields = filter_argument_fields(fields, types, catalog)

    for {name, %{section: section}} <- Enum.sort(fields),
        section in sections,
        do: symbol_item(name)
  end

  defp reference_field_sections(:atomic_reference_field), do: ["attributes"]

  defp reference_field_sections(:reference_field),
    do: ["attributes", "calculations", "aggregates"]

  defp filter_argument_fields(fields, :var_args, _catalog), do: fields

  defp filter_argument_fields(fields, types, catalog) do
    Map.filter(fields, fn {_name, field} ->
      argument = typed_field_reference(field, catalog)
      Enum.any?(types, &Ash.Query.Function.compatible_expr_type?(argument, &1))
    end)
  end

  defp expression_keyword_items(types, {:keyword_options, selected}) do
    if expression_keyword_fields(types) == [],
      do: :unknown,
      else: {:ok, expression_keyword_keys(types, selected)}
  end

  defp expression_keyword_items(types, {:keyword_value, key, path}) do
    definitions =
      for {name, definition} <- expression_keyword_fields(types),
          Atom.to_string(name) == key,
          do: definition

    case definitions do
      [] ->
        :unknown

      definitions ->
        types = Enum.map(definitions, &(&1[:type] || :any))

        literals =
          if path in [[], :symbol] do
            definitions
            |> Enum.flat_map(&Types.finite_values(&1[:type], &1[:constraints]))
            |> literal_items(path, [])
          else
            []
          end

        {:value, path, types, literals}
    end
  end

  defp expression_keyword_items(_types, _path), do: :positional

  defp expression_keyword_fields(:var_args), do: []

  defp expression_keyword_fields(types) do
    types
    |> Enum.flat_map(fn
      {:keyword, constraints} -> Keyword.get(constraints, :fields, [])
      _ -> []
    end)
  end

  defp expression_keyword_keys(types, selected) do
    fields = types |> expression_keyword_fields() |> Enum.uniq_by(&elem(&1, 0))

    for {key, definition} <- Enum.sort(fields),
        name = Atom.to_string(key),
        name not in selected do
      item = %{label: name, kind: 10, insertText: name <> ": "}
      if doc = definition[:doc], do: Map.put(item, :documentation, doc), else: item
    end
  end

  defp expression_argument_literals(types, path) when is_list(types) and path in [[], :symbol] do
    values =
      Enum.flat_map(types, fn
        {type, constraints} when is_list(constraints) -> Types.finite_values(type, constraints)
        type -> Types.finite_values(type, nil)
      end)

    literal_items(values, path, [])
  end

  defp expression_argument_literals(_types, _path), do: []

  def literal_items(values, spelling, selected) do
    selected = MapSet.new(selected, &Literal.text/1)

    for value <- values,
        text = Literal.text(value),
        spelling != :symbol or String.starts_with?(text, ":"),
        not MapSet.member?(selected, text),
        uniq: true,
        do: %{label: text, kind: 12, insertText: text}
  end

  defp completion_values(root, path, scope, sources, extensions, bindings, find_field) do
    with {:ok, module} <- resource_name(root),
         {:ok, scope} <- expression_scope(path, scope) do
      project = Parser.project_declarations(sources.())
      {modules, schemas} = field_inventory(root, project, extensions, bindings)

      case find_field.([module], scope, modules, schemas) do
        %{type: type} = field ->
          Types.finite_values(type, Map.get(field, :constraints), Types.catalog(project))

        _ ->
          []
      end
    else
      _ -> []
    end
  end

  defp known_expression_argument({kind, value}, _stack, _inventory)
       when kind in [:literal, :string],
       do: {:ok, value}

  defp known_expression_argument({:symbol, name}, _stack, _inventory) do
    {:ok, String.to_existing_atom(name)}
  rescue
    ArgumentError -> :unknown
  end

  defp known_expression_argument({:list, values}, stack, inventory),
    do: known_expression_values(values, stack, inventory)

  defp known_expression_argument({:tuple, values}, stack, inventory) do
    with {:ok, values} <- known_expression_values(values, stack, inventory),
         do: {:ok, List.to_tuple(values)}
  end

  defp known_expression_argument({:option, {kind, key}, value}, stack, inventory)
       when kind in [:symbol, :string],
       do: known_expression_argument({:option, key, value}, stack, inventory)

  defp known_expression_argument({:option, key, value}, stack, inventory) when is_binary(key) do
    with {:ok, key} <- known_expression_argument({:symbol, key}, stack, inventory),
         {:ok, value} <- known_expression_argument(value, stack, inventory) do
      {:ok, {key, value}}
    end
  end

  defp known_expression_argument({:reference, ["arg", name]}, _stack, inventory),
    do: known_expression_input(name, inventory)

  defp known_expression_argument({:call, "arg", [{kind, name}]}, _stack, inventory)
       when kind in [:literal, :symbol, :string] and is_binary(name),
       do: known_expression_input(name, inventory)

  defp known_expression_argument({:call, name, values}, _stack, _inventory)
       when Literal.is_constructor(name),
       do: Literal.static_constructor_value(name, values)

  defp known_expression_argument({:pin, value}, stack, inventory),
    do: known_expression_argument(value, stack, inventory)

  defp known_expression_argument(_argument, [], _inventory), do: :unknown

  defp known_expression_argument(argument, stack, inventory) do
    case Parser.expression_reference_path(argument) do
      [_ | _] = path -> known_expression_field(path, stack, inventory)
      nil -> computed_expression_argument(argument, stack, inventory)
    end
  end

  defp known_expression_input(name, %{inputs: inputs, catalog: catalog}) do
    case Map.fetch(inputs, name) do
      {:ok, field} -> {:ok, typed_field_reference(field, catalog)}
      :error -> :unknown
    end
  end

  defp known_expression_field(reference, stack, %{
         modules: modules,
         schemas: schemas,
         catalog: catalog
       }) do
    with {name, path} <- List.pop_at(reference, -1),
         module when is_binary(module) <- resource_at(stack, path, modules, schemas, :expression),
         {:ok, field} <-
           Map.fetch(fields_for(module, modules, schemas, MapSet.new(), :expression), name) do
      field = resolve_aggregate_type(field, module, name, modules, schemas, MapSet.new())
      {:ok, typed_field_reference(field, catalog)}
    else
      _ -> :unknown
    end
  end

  defp computed_expression_argument(
         {:operator, :|>, receiver, {:call, "call", [target | args]}},
         stack,
         inventory
       ),
       do:
         computed_expression_argument(
           {:call, "call", [target, receiver | args]},
           stack,
           inventory
         )

  defp computed_expression_argument(
         {:operator, :|>, receiver, {:call, name, args}},
         stack,
         inventory
       ),
       do: computed_expression_argument({:call, name, [receiver | args]}, stack, inventory)

  defp computed_expression_argument({:operator, operator, left, right}, stack, inventory) do
    infer_expression_result(Ash.Filter.get_operator(operator), [left, right], stack, inventory)
  end

  defp computed_expression_argument({:call, name, [value]}, [_ | parents], inventory)
       when name in ["parent", "source", "parent_expr"],
       do: known_expression_argument(value, parents, inventory)

  defp computed_expression_argument({:call, "type", [_, type | _]}, stack, inventory) do
    with {:ok, type} <- known_expression_argument(type, stack, inventory),
         %Ash.Query.Ref{} = reference <-
           Expression.function_result_reference(Ash.Query.Function.Type, [nil, type]) do
      {:ok, reference}
    else
      _ -> :unknown
    end
  end

  defp computed_expression_argument(
         {:call, "call", [{kind, _} = target | args]},
         stack,
         inventory
       )
       when kind in [:symbol, :quoted_call_target],
       do:
         named_expression_result(Parser.explicit_expression_path(target), args, stack, inventory)

  defp computed_expression_argument({:call, name, args}, stack, inventory) do
    {path, [name]} = name |> String.split(".") |> Enum.split(-1)
    named_expression_result({path, name}, args, stack, inventory)
  end

  defp computed_expression_argument(_, _stack, _inventory), do: :unknown

  defp named_expression_result({path, name}, args, stack, inventory) do
    %{modules: modules, schemas: schemas, functions: functions, catalog: catalog} = inventory

    with [target | _] = scope <- resource_stack_at(stack, path, modules, schemas, :expression) do
      args = Expression.group_keyword_arguments(args)

      calculation =
        if Expression.keyword_arguments?(args) do
          target |> fields_for(modules, schemas, MapSet.new(), :expression) |> Map.get(name)
        end

      cond do
        match?(%{section: "calculations"}, calculation) ->
          {:ok, typed_field_reference(calculation, catalog)}

        Ash.Filter.custom_expression_module(name) ->
          # Native custom expressions don't declare return types.
          :unknown

        true ->
          function =
            Enum.find(Ash.Filter.builtin_functions(), &(Atom.to_string(&1.name()) == name)) ||
              layer_function_module(name, functions.(target))

          infer_expression_result(function, args, scope, inventory)
      end
    else
      _ -> :unknown
    end
  end

  defp infer_expression_result(nil, _arguments, _stack, _inventory), do: :unknown

  defp infer_expression_result(function, arguments, stack, inventory) do
    with {:ok, values} <- known_expression_values(arguments, stack, inventory),
         %Ash.Query.Ref{} = reference <- Expression.function_result_reference(function, values) do
      {:ok, reference}
    else
      _ -> :unknown
    end
  end

  defp known_expression_values(arguments, stack, inventory) do
    arguments
    |> Enum.reduce_while({:ok, []}, fn argument, {:ok, known} ->
      case known_expression_argument(argument, stack, inventory) do
        {:ok, value} -> {:cont, {:ok, [value | known]}}
        :unknown -> {:halt, :unknown}
      end
    end)
    |> case do
      {:ok, known} -> {:ok, Enum.reverse(known)}
      :unknown -> :unknown
    end
  end

  defp typed_field_reference(field, catalog) do
    type = field |> Map.get(:type) |> Types.resolve(catalog) |> resolved_field_type()
    constraints = Map.get(field, :constraints)
    constraints = if Keyword.keyword?(constraints), do: constraints, else: []
    %Ash.Query.Ref{attribute: %{type: type, constraints: constraints}}
  end

  defp resolved_field_type({:new_type, subtype}), do: resolved_field_type(subtype)
  defp resolved_field_type({:array, subtype}), do: {:array, resolved_field_type(subtype)}
  defp resolved_field_type({:embedded_resource, _}), do: Ash.Type.Map
  defp resolved_field_type(type), do: type

  defp data_layer_functions(target, modules, extensions, bindings, compiled_names) do
    case Map.fetch(modules, target) do
      {:ok, node} ->
        layer =
          Declarations.completion_data_layer(node, Map.values(modules), extensions, bindings)

        if Code.ensure_loaded?(layer) && function_exported?(layer, :functions, 1) do
          catalog = compiled_names.()[:expression_functions] || %{}
          Compiled.expression_functions(target, inspect(layer), catalog)
        else
          []
        end

      :error ->
        Compiled.expression_functions(target)
    end
  end

  defp parent_functions([_current, _parent | _], true) do
    [
      Map.merge(function_item("parent", false), %{
        detail: "parent(expression)",
        documentation:
          "Evaluates the expression in the immediately enclosing query scope. In a join filter, this is the resource before that relationship hop. Nest parent(...) to reach an earlier scope."
      })
    ]
  end

  defp parent_functions(_stack, _local_call?), do: []

  defp expression_functions(upsert?, layer_functions, local_call?) do
    literals =
      for {name, {signature, documentation}} <- Literal.portable_literals(), local_call? do
        Map.merge(function_item(name, false), %{detail: signature, documentation: documentation})
      end

    builtin =
      for module <- Ash.Filter.builtin_functions() do
        name = Atom.to_string(module.name())
        expression_function_item(name, Ash.Query.Function.argument_signatures(module), module)
      end

    custom =
      for module <- Ash.Filter.custom_expression_modules(),
          is_atom(module),
          Code.ensure_loaded?(module),
          function_exported?(module, :name, 0),
          function_exported?(module, :arguments, 0),
          name = Atom.to_string(module.name()),
          Identifier.field?(name) do
        expression_function_item(name, module.arguments(), module)
      end

    special = if upsert?, do: [function_item("upsert_conflict", false)], else: []

    layer =
      for %{"name" => name, "zero_arity" => zero_arity?} = function <- layer_functions,
          Identifier.field?(name) do
        case Aliases.compiled_module(function["module"]) do
          module when is_atom(module) and not is_nil(module) ->
            if Code.ensure_loaded?(module) and function_exported?(module, :args, 0) do
              expression_function_item(
                name,
                Ash.Query.Function.argument_signatures(module),
                module
              )
            else
              function_item(name, zero_arity?)
            end

          nil ->
            function_item(name, zero_arity?)
        end
      end

    (literals ++ custom ++ builtin ++ layer ++ special)
    |> Enum.uniq_by(& &1.label)
    |> Enum.sort_by(& &1.label)
  end

  defp expression_function_item(name, signatures, module) do
    signature =
      case signatures do
        :var_args ->
          name <> "(…)"

        signatures ->
          Enum.map_join(Enum.uniq(signatures), "\n", fn types ->
            name <> "(" <> Enum.map_join(types, ", ", &signature_type/1) <> ")"
          end)
      end

    item = Map.put(function_item(name, signatures == [[]]), :detail, signature)

    case Code.fetch_docs(module) do
      {:docs_v1, _, _, _, %{"en" => documentation}, _, _} ->
        Map.put(item, :documentation, documentation)

      _ ->
        item
    end
  end

  defp signature_type({:keyword, constraints}) do
    fields = Keyword.get(constraints, :fields, [])

    options =
      Enum.map_join(fields, ", ", fn {name, opts} -> "#{name}: #{inspect(opts[:type])}" end)

    "[" <> options <> "]"
  end

  defp signature_type(type), do: inspect(type)

  defp function_item(name, no_arguments?) do
    body = if no_arguments?, do: "()", else: "($0)"
    %{label: name, kind: 3, insertText: name <> body, insertTextFormat: 2}
  end

  defp upsert_condition?(path) do
    case Enum.reverse(path) do
      [%Node{name: "upsert_condition"}, %Node{name: "create"}, %Node{name: "actions"} | _] ->
        true

      _ ->
        false
    end
  end

  defp expression_field_items(fields) do
    for name <- fields |> Map.keys() |> Enum.sort(),
        Identifier.field?(name) and name not in @reserved,
        do: %{label: name, kind: 5, insertText: name}
  end

  defp sort_items(
         root,
         path,
         scope,
         sources,
         registered_extensions,
         bindings,
         mode,
         spelling \\ :symbol
       ) do
    with {:ok, module} <- resource_name(root),
         {:ok, scope} <- expression_scope(path, scope) do
      {modules, schemas} = field_inventory(root, sources, registered_extensions, bindings)
      fields = fields_at([module], scope, modules, schemas, mode)

      for {name, %{sortable?: true, public?: public?} = field} <- Enum.sort(fields),
          mode == :sort or public?,
          item = sort_item(name, field, spelling) do
        item
      end
    else
      _ -> []
    end
  end

  defp sort_item(
         name,
         %{section: "relationships", cardinality: cardinality, destination: destination},
         :quoted
       )
       when cardinality != :many and is_binary(destination) do
    if quoted_sort_name?(name), do: %{label: name, kind: 10, insertText: quoted_sort_text(name)}
  end

  defp sort_item(_name, %{section: "relationships"}, _spelling), do: nil

  defp sort_item(name, _field, :quoted) do
    if quoted_sort_name?(name), do: %{label: name, kind: 5, insertText: quoted_sort_text(name)}
  end

  defp sort_item(name, _field, :symbol) do
    text = if Identifier.field?(name), do: name, else: ":" <> Jason.encode!(name)
    %{label: name, kind: 5, insertText: text}
  end

  defp quoted_sort_name?(name),
    do:
      name != "" and not String.contains?(name, [",", "."]) and
        not String.starts_with?(name, ["+", "-"])

  defp quoted_sort_text(name) do
    encoded = Jason.encode!(name)
    binary_part(encoded, 1, byte_size(encoded) - 2)
  end

  def filter_items(
        root,
        path,
        selectors,
        sources,
        registered_extensions,
        bindings,
        compiled_names,
        segments \\ [],
        visibility \\ :all
      ) do
    with {:ok, module} <- resource_name(root),
         {:ok, scope} <- expression_scope(path, segments) do
      {modules, schemas} = field_inventory(root, sources, registered_extensions, bindings)

      functions =
        &data_layer_functions(&1, modules, registered_extensions, bindings, compiled_names)

      filter_scope([module], scope, selectors, modules, schemas, visibility, functions)
    else
      _ -> []
    end
  end

  defp filter_scope(stack, scope, [selector | rest], modules, schemas, visibility, functions) do
    fields = filter_fields(stack, scope, modules, schemas, visibility)

    case Map.get(fields, selector) do
      %{section: "relationships", destination: destination} when is_binary(destination) ->
        new_scope = scope ++ [{:enter, {:path, [selector]}}]
        filter_scope(stack, new_scope, rest, modules, schemas, visibility, functions)

      %{section: section, filterable?: filterable?}
      when section != "relationships" and rest == [] ->
        target = resource_at(stack, scope, modules, schemas, :filter)
        predicate_items(visibility, filterable?, functions.(target))

      _ ->
        []
    end
  end

  defp filter_scope(stack, scope, [], modules, schemas, visibility, _functions) do
    fields = filter_fields(stack, scope, modules, schemas, visibility)

    if map_size(fields) == 0 do
      []
    else
      logical = ~w(and or not is_nil)
      field_items = Enum.map(Map.keys(fields) -- logical, &filter_item(&1, 5))
      Enum.map(logical, &filter_item(&1, 14)) ++ Enum.sort_by(field_items, & &1.label)
    end
  end

  defp filter_value_field(stack, scope, [selector | rest], modules, schemas, visibility) do
    fields = filter_fields(stack, scope, modules, schemas, visibility)

    case Map.get(fields, selector) do
      %{section: "relationships", destination: destination} when is_binary(destination) ->
        scope = scope ++ [{:enter, {:path, [selector]}}]
        filter_value_field(stack, scope, rest, modules, schemas, visibility)

      %{section: section, filterable?: filterable?} = field when section != "relationships" ->
        if field_value_predicate?(rest, filterable?), do: field

      _ ->
        nil
    end
  end

  defp filter_value_field(_stack, _scope, [], _modules, _schemas, _visibility), do: nil

  defp field_value_predicate?([], _filterable?), do: true

  defp field_value_predicate?([operator], filterable?) do
    case Ash.Filter.get_operator(operator) do
      Ash.Query.Operator.Eq ->
        true

      _ when filterable? in [:simple_equality, {:symbol, "simple_equality"}] ->
        false

      module ->
        module in [
          Ash.Query.Operator.NotEq,
          Ash.Query.Operator.In,
          Ash.Query.Operator.GreaterThan,
          Ash.Query.Operator.GreaterThanOrEqual,
          Ash.Query.Operator.LessThan,
          Ash.Query.Operator.LessThanOrEqual
        ]
    end
  end

  defp field_value_predicate?(_path, _filterable?), do: false

  defp filter_fields(stack, scope, modules, schemas, visibility) do
    stack
    |> fields_at(scope, modules, schemas, :filter)
    |> Map.filter(fn {_name, field} ->
      field.filterable? not in [false, "false"] and (visibility == :all or field.public?)
    end)
  end

  defp predicate_items(_visibility, filterable?, _layer_functions)
       when filterable? in [:simple_equality, {:symbol, "simple_equality"}],
       do: Enum.map(["eq", "equals"], &filter_item(&1, 14))

  defp predicate_items(visibility, _filterable?, layer_functions) do
    operators =
      for module <- Ash.Filter.builtin_predicate_operators(), do: Atom.to_string(module.name())

    predicates =
      for module <- Ash.Filter.builtin_functions(),
          module.predicate?(),
          visibility == :all or not module.private?(),
          do: Atom.to_string(module.name())

    aliases = Enum.filter(~w(equals not_equals gt gte lt lte), &Ash.Filter.get_operator/1)

    builtin_names = MapSet.new(Ash.Filter.builtin_functions(), &Atom.to_string(&1.name()))

    layer_predicates =
      for %{"name" => name, "predicate" => true, "private" => private?} <- layer_functions,
          not MapSet.member?(builtin_names, name),
          visibility == :all or not private?,
          do: name

    (operators ++ predicates ++ layer_predicates ++ aliases ++ ["not"])
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&filter_item(&1, 14))
  end

  defp filter_item(name, kind) do
    key = if Identifier.field?(name), do: name, else: Jason.encode!(name)
    %{label: name, kind: kind, insertText: key <> ": "}
  end

  defp field_inventory(root, sources, registered_extensions, bindings)
       when is_function(sources) do
    field_inventory(
      root,
      Parser.project_declarations(sources.()),
      registered_extensions,
      bindings
    )
  end

  defp field_inventory(root, project, registered_extensions, bindings) do
    modules =
      for %Node{} = node <- [root | project],
          {:ok, name} <- [resource_name(node)],
          into: %{},
          do: {name, node}

    extensions =
      Declarations.completion_extensions(
        :resource,
        registered_extensions,
        Map.values(modules),
        project,
        bindings
      )

    {modules, field_schemas(extensions)}
  end

  defp field_schemas(extensions) do
    for extension <- extensions,
        section <- extension.sections(),
        name = Atom.to_string(section.name),
        name in @field_sections,
        reduce: %{} do
      schemas ->
        entities =
          section
          |> Declarations.section_entities([section.name], extensions)
          |> Map.new(&{Atom.to_string(&1.name), &1.schema})

        Map.update(schemas, name, entities, &Map.merge(&1, entities))
    end
  end

  defp resource_name(%Node{name: "resource", arguments: [name]}),
    do: {:ok, canonical_module_name(name)}

  defp resource_name(%Node{name: "fragment", arguments: [name, "for", "resource"]}),
    do: {:ok, canonical_module_name(name)}

  defp resource_name({:reference, parts}), do: resource_name(Enum.join(parts, "."))
  defp resource_name(name) when is_binary(name), do: {:ok, canonical_module_name(name)}

  defp resource_name(_), do: :error

  defp canonical_module_name("Elixir." <> name), do: name
  defp canonical_module_name(name), do: name

  defp expression_mode(root, [%Node{name: "dsl"} | path], sources, extensions, bindings),
    do: expression_mode(root, path, sources, extensions, bindings)

  defp expression_mode(
         root,
         [
           %Node{name: "pipelines"},
           %Node{name: "pipeline", arguments: [{:symbol, pipeline}]} = definition,
           step
         ],
         sources,
         _extensions,
         _bindings
       ) do
    if Parser.checked_atomic_set_expression?(step) do
      project =
        if is_function(sources), do: Parser.project_declarations(sources.()), else: sources

      caller_types =
        for {_, action} <- effective_pipeline_callers(root, pipeline, definition, step, project),
            uniq: true,
            do: action.type

      if caller_types == ["create"], do: :atomic_insert, else: :expression
    else
      :expression
    end
  end

  defp expression_mode(root, [%Node{name: "changes"}, step], sources, extensions, bindings) do
    if Parser.checked_atomic_set_expression?(step) do
      {types, callers} = global_behavior_context(root, step, sources, extensions, bindings)

      if types == ["create"] or
           (callers != [] and Enum.all?(callers, fn {_, action} -> action.type == "create" end)) do
        :atomic_insert
      else
        :expression
      end
    else
      :expression
    end
  end

  defp expression_mode(
         _root,
         [%Node{name: "actions"}, %Node{name: "create", arguments: [name | _]}, step],
         _sources,
         _extensions,
         _bindings
       ) do
    if Parser.checked_atomic_set_expression?(step) and
         ActionGuards.possible?(option(step, "where", nil), field_name(name)) do
      :atomic_insert
    else
      :expression
    end
  end

  defp expression_mode(_root, _path, _sources, _extensions, _bindings), do: :expression

  defp expression_scope([%Node{name: "dsl"} | rest], segments),
    do: expression_scope(rest, segments)

  defp expression_scope(
         [%Node{name: "relationships"}, %Node{arguments: [name, _target | _]} | _],
         segments
       ) do
    case field_name(name) do
      nil -> :error
      name -> {:ok, [{:enter, {:path, [name]}} | segments]}
    end
  end

  defp expression_scope(
         [%Node{name: "aggregates"}, %Node{arguments: [_, target | _]} | path],
         segments
       ) do
    case Enum.find(path, &(&1.name == "join_filter")) do
      %Node{arguments: [join_path | _]} ->
        case Parser.expression_target(join_path) do
          {:path, relationships} ->
            # Each join filter hop contributes its own parent resource.
            scopes = Enum.map(relationships, &{:enter, {:path, [&1]}})
            {:ok, scopes ++ segments}

          _ ->
            :error
        end

      nil ->
        case Parser.expression_target(target) do
          nil -> :error
          target -> {:ok, [{:enter, target} | segments]}
        end
    end
  end

  defp expression_scope([%Node{name: section} | _], _segments)
       when section in ["relationships", "aggregates"],
       do: :error

  defp expression_scope(_, segments), do: {:ok, segments}

  defp fields_at(stack, path, modules, schemas, mode \\ :expression) do
    case resource_at(stack, path, modules, schemas, mode) do
      nil -> %{}
      module -> fields_for(module, modules, schemas, MapSet.new(), sort_lookup_mode(mode))
    end
  end

  defp typed_fields_at(stack, path, modules, schemas, mode \\ :expression) do
    case resource_at(stack, path, modules, schemas, mode) do
      nil ->
        %{}

      module ->
        Map.new(fields_for(module, modules, schemas, MapSet.new(), mode), fn {name, field} ->
          {name, resolve_aggregate_type(field, module, name, modules, schemas, MapSet.new())}
        end)
    end
  end

  defp resolve_aggregate_type(
         %{aggregate_type_source: {kind, target, input}} = field,
         module,
         name,
         modules,
         schemas,
         seen
       ) do
    key = {module, name}

    if MapSet.member?(seen, key) do
      field
    else
      input =
        aggregate_input_type(kind, target, input, module, modules, schemas, MapSet.put(seen, key))

      case Ash.Query.Aggregate.kind_to_type(
             kind,
             Map.get(input, :type),
             Map.get(input, :constraints)
           ) do
        {:ok, type, constraints} -> %{field | type: type, constraints: constraints}
        {:error, _} -> field
      end
    end
  end

  defp resolve_aggregate_type(field, _module, _name, _modules, _schemas, _seen), do: field

  defp aggregate_input_type(kind, target, input, module, modules, schemas, seen) do
    with true <- kind not in [:count, :exists],
         true <- is_binary(input),
         target when is_binary(target) <-
           resource_at([module], [{:enter, target}], modules, schemas, :expression),
         {:ok, field} <-
           Map.fetch(fields_for(target, modules, schemas, MapSet.new(), :expression), input) do
      resolve_aggregate_type(field, target, input, modules, schemas, seen)
    else
      _ -> %{}
    end
  end

  defp resource_at(stack, path, modules, schemas, mode),
    do: List.first(resource_stack_at(stack, path, modules, schemas, mode))

  defp resource_stack_at(
         [_current, parent | ancestors],
         [:parent | rest],
         modules,
         schemas,
         mode
       ),
       do: resource_stack_at([parent | ancestors], rest, modules, schemas, mode)

  defp resource_stack_at([_current | _], [:parent | _], _modules, _schemas, _mode), do: []

  defp resource_stack_at(stack, [{:enter, {:module, :self}} | rest], modules, schemas, mode) do
    # Query scopes change the current resource while __MODULE__ refers to the declaration.
    resource_stack_at([List.last(stack) | stack], rest, modules, schemas, mode)
  end

  defp resource_stack_at(stack, [{:enter, {:module, target}} | rest], modules, schemas, mode),
    do: resource_stack_at([target | stack], rest, modules, schemas, mode)

  defp resource_stack_at(
         _stack,
         [{:enter, {:path, [_ | _]}} | _],
         _modules,
         _schemas,
         :atomic_insert
       ),
       do: []

  defp resource_stack_at(
         [current | _] = stack,
         [{:enter, {:path, path}} | rest],
         modules,
         schemas,
         mode
       ) do
    # Entering a relationship's query scope is separate from sorting through it.
    case related_module(current, path, modules, schemas, :expression) do
      nil -> []
      destination -> resource_stack_at([destination | stack], rest, modules, schemas, mode)
    end
  end

  defp resource_stack_at(
         [current | _] = stack,
         [{:load_through, name, kind} | rest],
         modules,
         schemas,
         {:load, catalog} = mode
       ) do
    fields = fields_for(current, modules, schemas, MapSet.new(), :filter)

    case load_destination(Map.get(fields, name), kind, catalog) do
      nil -> []
      destination -> resource_stack_at([destination | stack], rest, modules, schemas, mode)
    end
  end

  defp resource_stack_at(stack, [{:load_through, name, :value} | rest], modules, schemas, mode),
    do: resource_stack_at(stack, [{:enter, {:path, [name]}} | rest], modules, schemas, mode)

  defp resource_stack_at(
         _stack,
         [{:load_through, _name, :calculation} | _],
         _modules,
         _schemas,
         _mode
       ),
       do: []

  defp resource_stack_at([current | ancestors], path, modules, schemas, mode) do
    case related_module(current, path, modules, schemas, mode) do
      nil -> []
      target -> [target | ancestors]
    end
  end

  defp related_module(module, [segment | rest], modules, schemas, mode) do
    fields = fields_for(module, modules, schemas, MapSet.new(), sort_lookup_mode(mode))

    case Map.get(fields, segment) do
      %{sortable?: false} when mode in [:sort, :public_sort] ->
        nil

      %{cardinality: :many} when mode in [:sort, :public_sort] ->
        nil

      %{public?: false} when mode == :public_sort ->
        nil

      %{destination: destination} when is_binary(destination) ->
        related_module(destination, rest, modules, schemas, mode)

      _ ->
        nil
    end
  end

  defp related_module(module, [], _modules, _schemas, _mode), do: module

  defp load_destination(%{variants: variants}, kind, catalog) do
    destinations = Enum.map(variants, &load_destination(&1, kind, catalog))

    if Enum.all?(destinations), do: {:shared_load, Enum.uniq(destinations)}
  end

  defp load_destination(%{wildcard: members}, :value, catalog) do
    case wildcard_resources(members, catalog) do
      [] -> nil
      resources -> {:shared_load, resources}
    end
  end

  defp load_destination(%{destination: destination}, :value, _catalog)
       when is_binary(destination),
       do: destination

  defp load_destination(%{section: section} = field, kind, catalog)
       when {section, kind} in [
              {"attributes", :value},
              {"calculations", :calculation},
              {"union_members", :value}
            ] do
    cond do
      embedded = Types.embedded_resource(field.type, catalog) ->
        inspect_module(embedded)

      members = Types.union_members(field.type, Map.get(field, :constraints), catalog) ->
        {:union_load, members}

      true ->
        nil
    end
  end

  defp load_destination(_field, _kind, _catalog), do: nil

  defp wildcard_resources(members, catalog) do
    members
    |> Enum.flat_map(fn {_key, %{type: type}} ->
      case Types.embedded_resource(type, catalog) do
        nil -> []
        resource -> [inspect_module(resource)]
      end
    end)
    |> Enum.uniq()
  end

  defp sort_lookup_mode({:load, _catalog}), do: :filter
  defp sort_lookup_mode(:public_sort), do: :sort
  defp sort_lookup_mode(mode), do: mode

  defp fields_for(module, modules, schemas, visited, mode, kind \\ :resource)

  defp fields_for(module, modules, schemas, visited, :atomic_insert, kind) do
    module
    |> fields_for(modules, schemas, visited, :expression, kind)
    |> Map.reject(fn {_name, field} ->
      field.section == "relationships" or Map.get(field, :related_aggregate?, false)
    end)
  end

  defp fields_for({:union_load, members}, _modules, _schemas, _visited, _mode, _kind) do
    members
    |> Map.new(fn {name, member} -> {name, Map.put(member, :section, "union_members")} end)
    |> Map.put("*", %{section: "union_members", wildcard: members})
  end

  defp fields_for({:shared_load, destinations}, modules, schemas, visited, mode, kind) do
    [first | rest] =
      Enum.map(destinations, &fields_for(&1, modules, schemas, visited, mode, kind))

    for {name, %{section: section} = field} <- first,
        variants = Enum.map(rest, &Map.get(&1, name)),
        Enum.all?(variants, &match?(%{section: ^section}, &1)),
        into: %{} do
      {name, Map.put(field, :variants, [field | variants])}
    end
  end

  defp fields_for(module, modules, schemas, visited, mode, kind) do
    module = canonical_module_name(module)

    if MapSet.member?(visited, module) do
      %{}
    else
      visited = MapSet.put(visited, module)

      case Map.fetch(modules, module) do
        {:ok, %Node{children: children} = node} when is_list(children) ->
          inherited =
            fragment_fields(Parser.resource_fragments(node), modules, schemas, visited, mode)

          fields = fields_in(children, module, schemas, mode, inherited)

          if kind == :resource do
            add_temporal_fields(fields, attached_temporal_options(node, modules, visited))
          else
            fields
          end

        {:ok, _} ->
          %{}

        :error when kind == :fragment ->
          case Compiled.fragment(module) do
            {:ok, config, attachments} ->
              inherited = fragment_fields(attachments, modules, schemas, visited, mode)
              merge_fragment_fields(inherited, Compiled.fragment_fields(config, mode))

            :error ->
              %{}
          end

        :error ->
          Compiled.fields(module, mode)
      end
    end
  end

  defp add_temporal_fields(fields, options) when map_size(options) == 0, do: fields

  defp add_temporal_fields(fields, options) do
    fields
    |> put_temporal_field(temporal_period_name(options), Ash.Type.Range,
      inner_type: :utc_datetime_usec,
      lower: [inclusive?: true],
      upper: [inclusive?: false]
    )
    |> put_temporal_field(field_name(options[:recorded_at]), Ash.Type.UtcDatetimeUsec, [])
  end

  defp put_temporal_field(fields, nil, _type, _constraints), do: fields

  defp put_temporal_field(fields, name, type, constraints) do
    Map.put_new(
      fields,
      name,
      Map.merge(attribute(false, true, false, true), %{
        type: type,
        constraints: constraints
      })
    )
  end

  defp fragment_fields(fragments, modules, schemas, visited, mode) do
    Enum.reduce(fragments, %{}, fn fragment, fields ->
      merge_fragment_fields(
        fields,
        fields_for(fragment, modules, schemas, visited, mode, :fragment)
      )
    end)
  end

  defp merge_fragment_fields(fields, inherited) do
    Map.merge(fields, inherited, fn
      _name, %{section: "attributes"} = declared, %{belongs_to_key?: true}
      when not is_map_key(declared, :belongs_to_key?) ->
        declared

      _name, _previous, field ->
        field
    end)
  end

  defp fields_in(nodes, module, schemas, mode, fields) do
    Enum.reduce(nodes, fields, fn
      %Node{name: "dsl", children: children}, fields when is_list(children) ->
        fields_in(children, module, schemas, mode, fields)

      %Node{name: section, children: children} = node, fields
      when section in @field_sections and is_list(children) ->
        schema = Map.fetch!(schemas, section)
        node = ResourceSyntax.normalize(node)

        Enum.reduce(node.children, fields, fn
          %Node{name: "timestamps"} = node, fields when section == "attributes" ->
            timestamp = Map.get(schema, "create_timestamp", [])

            info =
              attribute(
                false,
                sortable?(node, timestamp),
                public?(node, timestamp),
                filterable?(node, timestamp)
              )
              |> Map.put(:type, option(node, "type", timestamp[:type][:default]))

            Map.merge(fields, %{"inserted_at" => info, "updated_at" => info})

          %Node{name: entity, arguments: [name | args]} = field, fields ->
            with name when is_binary(name) <- field_name(name),
                 options when is_list(options) <- Map.get(schema, entity) do
              put_field(fields, field, name, section, args, module, options, mode)
            else
              _ -> fields
            end

          _, fields ->
            fields
        end)

      _, fields ->
        fields
    end)
  end

  defp put_field(fields, node, name, "attributes", args, _module, options, _mode) do
    writable? = option(node, "writable?", options[:writable?][:default]) not in ["false", false]

    info =
      attribute(
        writable?,
        sortable?(node, options),
        public?(node, options),
        filterable?(node, options)
      )
      |> Map.put(:type, List.first(args) || option(node, "type", options[:type][:default]))
      |> Map.put(
        :primary_key?,
        option(node, "primary_key?", options[:primary_key?][:default]) in [true, "true"]
      )
      |> Map.put(:constraints, option(node, "constraints", nil))
      |> Map.put(:node, node)

    Map.put(fields, name, info)
  end

  defp put_field(
         fields,
         %Node{name: "belongs_to"} = node,
         name,
         "relationships",
         args,
         module,
         options,
         mode
       ) do
    fields =
      if mode in [:expression, :filter, :sort],
        do: Map.put(fields, name, field_info(node, "relationships", args, module, options)),
        else: fields

    source = option(node, "source_attribute", nil)

    if option(node, "define_attribute?", options[:define_attribute?][:default]) in ["true", true] and
         !Parser.cursor_placeholder?(source) do
      source = field_name(source) || name <> "_id"
      writable = option(node, "writable?", options[:writable?][:default])
      writable = option(node, "attribute_writable?", writable)
      public = option(node, "attribute_public?", nil)

      public? =
        if public in [nil, "nil"], do: public?(node, options), else: public in ["true", true]

      Map.put_new(
        fields,
        source,
        attribute(writable not in ["false", false], true, public?, true)
        |> Map.merge(%{
          type: option(node, "attribute_type", options[:attribute_type][:default]),
          primary_key?:
            option(node, "primary_key?", options[:primary_key?][:default]) in [true, "true"],
          belongs_to_key?: true
        })
      )
    else
      fields
    end
  end

  defp put_field(fields, node, name, section, args, module, options, mode)
       when mode in [:expression, :filter, :sort],
       do: Map.put(fields, name, field_info(node, section, args, module, options))

  defp put_field(fields, _node, _name, _section, _args, _module, _options, _mode), do: fields

  defp attribute(writable?, sortable?, public?, filterable?),
    do: %{
      section: "attributes",
      writable?: writable?,
      sortable?: sortable?,
      public?: public?,
      filterable?: filterable?
    }

  defp field_info(node, "aggregates", [target | args], _module, options) do
    target =
      if target == "__MODULE__", do: {:module, :self}, else: Parser.expression_target(target)

    base = %{
      section: "aggregates",
      type: nil,
      constraints: nil,
      related_aggregate?: match?({:path, [_ | _]}, target),
      sortable?: sortable?(node, options),
      public?: public?(node, options),
      filterable?: filterable?(node, options)
    }

    case node.name do
      "custom" ->
        %{base | type: List.first(args)}

      name when is_map_key(@aggregate_kinds, name) ->
        input = List.first(args) || option(node, "field", nil)
        Map.put(base, :aggregate_type_source, {@aggregate_kinds[name], target, field_name(input)})

      _ ->
        base
    end
  end

  defp field_info(node, section, args, module, options) do
    %{
      section: section,
      type: if(section == "calculations", do: List.first(args)),
      constraints: if(section == "calculations", do: option(node, "constraints", nil)),
      destination: destination(section, args, module),
      read_action:
        if(section == "relationships", do: field_name(option(node, "read_action", nil))),
      through_path:
        if(section == "relationships",
          do: relationship_through_path(option(node, "through", nil))
        ),
      relationship_kind:
        if(section == "relationships" and not match?({:list, _}, option(node, "through", nil)),
          do: node.name
        ),
      join_resource:
        if(node.name == "many_to_many",
          do: destination("relationships", [option(node, "through", nil)], module)
        ),
      cardinality: if(node.name in ["has_many", "many_to_many"], do: :many),
      belongs_to?: node.name == "belongs_to" and section == "relationships",
      arguments: if(section == "calculations", do: argument_names(node), else: []),
      sortable?: sortable?(node, options),
      public?: public?(node, options),
      filterable?: filterable?(node, options)
    }
  end

  defp public?(node, options),
    do: option(node, "public?", options[:public?][:default]) in ["true", true]

  defp filterable?(node, options),
    do: option(node, "filterable?", options[:filterable?][:default])

  defp sortable?(node, options),
    do: option(node, "sortable?", options[:sortable?][:default]) not in ["false", false]

  defp option(node, name, default) do
    arguments =
      case List.last(node.arguments) do
        options when is_list(options) -> node.arguments ++ options
        _ -> node.arguments
      end

    Enum.reduce(arguments ++ List.wrap(node.children), default, fn
      {:option, ^name, value}, _ -> value
      {:option, {kind, ^name}, value}, _ when kind in [:symbol, :string] -> value
      %Node{name: ^name, arguments: [value]}, _ -> value
      _, value -> value
    end)
  end

  defp field_name({:symbol, name}), do: name
  defp field_name(name) when is_binary(name), do: name
  defp field_name(_), do: nil

  defp destination("relationships", ["__MODULE__" | _], module), do: module

  defp destination("relationships", [<<first, _::binary>> = module | _], _) when first in ?A..?Z,
    do: module

  defp destination(_, _, _), do: nil
end
