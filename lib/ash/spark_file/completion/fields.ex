# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Completion.Fields do
  @moduledoc false

  alias Ash.SparkFile.{Declarations, Identifier, Parser, Parser.Node, ResourceSyntax}
  alias Ash.SparkFile.Completion.Compiled

  @field_sections ["attributes", "relationships", "calculations", "aggregates"]
  @reserved ~w(actor arg context true false nil if cond not in and or do else end)

  @actions ~w(read create update destroy action)

  @sort_directions ~w(asc desc asc_nils_first asc_nils_last desc_nils_first desc_nils_last)

  def items(root, path, segments, sources, registered_extensions, bindings, compiled_names) do
    case List.pop_at(segments, -1) do
      {{:argument, spelling}, _scope} ->
        argument_items(root, path, sources, spelling)

      {{:filter_keys, selectors}, scope} ->
        filter_items(root, path, selectors, sources, registered_extensions, bindings, scope)

      {{:filter_input_keys, selectors}, scope} ->
        filter_items(
          root,
          path,
          selectors,
          sources,
          registered_extensions,
          bindings,
          scope,
          :public
        )

      {{:sort_fields, relationships}, scope} ->
        sort_items(root, path, scope ++ relationships, sources, registered_extensions, bindings)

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

      {kind, scope} when kind in [:aggregate_read_action, :query_read_actions] ->
        for %{name: name, requires_inputs?: required?} <-
              scoped_read_actions(root, path, scope, sources, registered_extensions, bindings),
            kind == :query_read_actions or not required?,
            uniq: true,
            do: symbol_item(name)

      {{:query_read_inputs, action, used}, scope} ->
        actions = scoped_read_actions(root, path, scope, sources, registered_extensions, bindings)

        inputs =
          for %{name: ^action, inputs: inputs} <- actions,
              name <- inputs,
              name not in used,
              uniq: true,
              do: name

        inputs |> Enum.sort() |> Enum.map(&filter_item(&1, 10))

      {:aggregate_field, scope} ->
        scoped_fields(root, path, scope, sources, registered_extensions, bindings, :aggregate)

      {kind, scope} when kind in [:reference_field, :atomic_reference_field] ->
        scoped_fields(root, path, scope, sources, registered_extensions, bindings, kind)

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

      {{:query_calculation_inputs, name, selected}, scope} ->
        scoped_load_entry(
          root,
          path,
          scope,
          sources,
          registered_extensions,
          bindings,
          name,
          selected,
          :alias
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

      {:query_calculations, scope} ->
        scoped_fields(root, path, scope, sources, registered_extensions, bindings, :calculation)

      {{:query_calculation_load_options, selected}, _scope} ->
        option_items([:args, :load_through], selected)

      {{:query_calculation_through_options, selected}, _scope} ->
        option_items([:load_through], selected)

      {{:aggregate_options, name, selected}, _scope} ->
        aggregate_options(name, selected)

      {{:query_build_options, selected}, _scope} ->
        option_items(Keyword.keys(Ash.Query.build_opts()), selected)

      {{:query_page_options, selected}, _scope} ->
        page_options(selected)

      {:load_through_kind, _scope} ->
        Enum.map(["attribute", "calculation"], &symbol_item/1)

      {{:query_combination_options, selected}, _scope} ->
        options =
          %Ash.Query.Combination{} |> Map.from_struct() |> Map.keys() |> List.delete(:type)

        option_items(options, selected)

      {{:aggregate_values, values}, _scope} ->
        Enum.map(values, &%{label: &1, kind: 12, insertText: &1})

      {:sort_directions, _scope} ->
        Enum.map(@sort_directions, &%{label: ":" <> &1, kind: 12, insertText: ":" <> &1})

      _ ->
        field_items(root, path, segments, sources, registered_extensions, bindings)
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
      {modules, schemas} = field_inventory(root, module, sources, extensions, bindings)

      related =
        for {name, %{section: "relationships"}} <-
              Enum.sort(fields_at([module], scope, modules, schemas)),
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
      {modules, schemas} = field_inventory(root, module, sources, extensions, bindings)

      {mode, sections} =
        case purpose do
          :aggregate -> {:filter, ["attributes", "calculations", "aggregates"]}
          :calculation -> {:expression, ["calculations"]}
          :reference_field -> {:expression, ["attributes", "calculations", "aggregates"]}
          :selection -> {:filter, ["attributes"]}
          :load -> {:filter, @field_sections}
          :unload -> {:filter, ["relationships", "calculations", "aggregates"]}
          :atomic_reference_field -> {:expression, ["attributes"]}
        end

      for {name, %{section: section}} <-
            Enum.sort(fields_at([module], scope, modules, schemas, mode)),
          section in sections and name not in selected,
          do: symbol_item(name)
    else
      _ -> []
    end
  end

  defp scoped_load_entry(root, path, scope, sources, extensions, bindings, name, selected, form) do
    with {:ok, module} <- resource_name(root),
         {:ok, scope} <- expression_scope(path, scope) do
      {modules, schemas} = field_inventory(root, module, sources, extensions, bindings)
      fields = fields_at([module], scope, modules, schemas, :filter)

      case Map.get(fields, name) do
        %{section: "calculations", arguments: arguments} ->
          names = if form == :alias, do: arguments, else: ["as" | arguments]

          calculation_input_items(names, selected)

        %{section: "relationships", destination: destination}
        when is_binary(destination) and form == :list ->
          fields = fields_at([destination], [], modules, schemas, :filter)
          for field <- Enum.sort(Map.keys(fields) -- selected), do: symbol_item(field)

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
      {modules, schemas} = field_inventory(root, module, sources, extensions, bindings)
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

  defp calculation_input_items(arguments, selected) do
    for key <- Enum.sort(Enum.uniq(arguments)), key not in selected, do: filter_item(key, 10)
  end

  defp scoped_read_actions(root, path, scope, sources, extensions, bindings) do
    with {:ok, module} <- resource_name(root),
         {:ok, scope} <- expression_scope(path, scope) do
      {modules, schemas} = field_inventory(root, module, sources, extensions, bindings)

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
            do: [%{name: "read", inputs: [], requires_inputs?: false}],
            else: []

        default_reads ++ Enum.flat_map(List.wrap(children), &read_action_details/1)

      _ ->
        []
    end)
  end

  defp read_actions(_), do: []

  defp read_action_details(%Node{name: "read", arguments: [name | _], children: children}) do
    arguments = for %Node{name: "argument"} = argument <- List.wrap(children), do: argument

    required? =
      Enum.any?(arguments, fn argument ->
        option(argument, "allow_nil?", true) in ["false", false] and
          option(argument, "default", nil) in ["nil", nil]
      end)

    inputs =
      for %Node{arguments: [name | _]} = argument <- arguments,
          option(argument, "public?", true) not in ["false", false],
          name = field_name(name),
          do: name

    if name = field_name(name) do
      [%{name: name, inputs: inputs, requires_inputs?: required?}]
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

  defp page_options(selected) do
    options = Keyword.merge(Ash.Page.Offset.page_opts(), Ash.Page.Keyset.page_opts())

    incompatible =
      cond do
        "offset" in selected -> ["before", "after"]
        "before" in selected -> ["offset", "after"]
        "after" in selected -> ["offset", "before"]
        true -> []
      end

    option_items(Keyword.keys(options), selected ++ incompatible)
  end

  defp option_items(options, selected) do
    for name <- options |> Enum.map(&Atom.to_string/1) |> Enum.sort(),
        name not in selected,
        do: %{label: name, kind: 10, insertText: name <> ": "}
  end

  defp argument_items(root, path, sources, spelling) do
    with {:ok, module} <- resource_name(root),
         %Node{} = owner <- argument_owner(path) do
      declarations = Parser.project_declarations(sources.())

      matching =
        Enum.find_value(declarations, fn node ->
          with {:ok, ^module} <- resource_name(node) do
            argument_owner_at(node.children, owner)
          else
            _ -> nil
          end
        end)

      [owner, matching]
      |> Enum.flat_map(&argument_names/1)
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.flat_map(&argument_item(&1, spelling))
    else
      _ -> []
    end
  end

  defp argument_owner([%Node{name: "dsl"} | rest]), do: argument_owner(rest)

  defp argument_owner([%Node{name: "actions"}, %Node{name: name} = owner | _])
       when name in @actions,
       do: owner

  defp argument_owner([%Node{name: "calculations"}, %Node{name: "calculate"} = owner | _]),
    do: owner

  defp argument_owner(_), do: nil

  defp argument_owner_at(children, owner) when is_list(children) do
    Enum.find_value(children, fn
      %Node{name: name, line: line, column: column} = found
      when name == owner.name and line == owner.line and column == owner.column ->
        found

      node ->
        argument_owner_at(node.children, owner)
    end)
  end

  defp argument_owner_at(_, _owner), do: nil

  defp argument_names(%Node{children: children}) when is_list(children) do
    for %Node{name: "argument", arguments: [name | _]} <- children,
        name = field_name(name),
        do: name
  end

  defp argument_names(_), do: []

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

  @action_attribute_options ~w(accept require_attributes allow_nil_input action_select upsert_fields)
  @write_actions ~w(create update destroy)

  def attribute_items(root, path, position, selected, sources, registered_extensions, bindings) do
    path = Enum.reject(path, &(&1.name == "dsl"))

    with {:ok, module} <- resource_name(root),
         mode when not is_nil(mode) <- attribute_list_mode(path, position) do
      {modules, schemas} = field_inventory(root, module, sources, registered_extensions, bindings)
      selected = MapSet.new(selected, &field_name/1)

      for {name, field} <- Enum.sort(fields_for(module, modules, schemas, MapSet.new(), mode)),
          field.section == "attributes",
          mode != :writable or field.writable?,
          not MapSet.member?(selected, name) do
        symbol_item(name)
      end
    else
      _ -> []
    end
  end

  def pipeline_items(root, project, selected) do
    fragments =
      for %Node{name: "fragment", arguments: [name, "for", "resource"]} = fragment <- project,
          into: %{},
          do: {canonical_module_name(name), fragment}

    roots =
      [root | Enum.filter(project, &(&1.arguments == root.arguments && &1.name == root.name))]

    inherited =
      roots
      |> Enum.flat_map(&Parser.resource_fragments/1)
      |> Enum.flat_map(&fragment_pipeline_names(&1, fragments, MapSet.new()))

    names = Enum.flat_map(roots, &pipeline_names(&1.children)) ++ inherited
    selected = MapSet.new(selected, &field_name/1)

    names
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.reject(&MapSet.member?(selected, &1))
    |> Enum.map(&symbol_item/1)
  end

  defp fragment_pipeline_names(name, fragments, seen) do
    name = canonical_module_name(name)

    if MapSet.member?(seen, name) do
      []
    else
      seen = MapSet.put(seen, name)

      {names, attachments} =
        case Map.fetch(fragments, name) do
          {:ok, fragment} ->
            {pipeline_names(fragment.children), Parser.resource_fragments(fragment)}

          :error ->
            case Compiled.fragment(name) do
              {:ok, config, attachments} ->
                {Enum.map(Ash.Resource.Info.pipelines(config), &Atom.to_string(&1.name)),
                 attachments}

              :error ->
                {[], []}
            end
        end

      names ++ Enum.flat_map(attachments, &fragment_pipeline_names(&1, fragments, seen))
    end
  end

  defp pipeline_names(nodes) do
    Enum.flat_map(nodes || [], fn
      %Node{name: "dsl", children: children} ->
        pipeline_names(children)

      %Node{name: "pipelines", children: pipelines} ->
        for %Node{name: "pipeline", arguments: [name | _]} <- pipelines || [],
            name = field_name(name),
            do: name

      _ ->
        []
    end)
  end

  defp symbol_item(name) do
    symbol = if Identifier.field?(name), do: ":" <> name, else: ":" <> Jason.encode!(name)
    %{label: symbol, kind: 5, insertText: symbol}
  end

  def attribute_list_mode([%Node{name: "identities"}, %Node{name: "identity"}], {:argument, 1}),
    do: :attributes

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

  def attribute_list_mode(_path, _position), do: nil

  defp action_attribute_mode(_action, "accept"), do: :writable
  defp action_attribute_mode("create", "upsert_fields"), do: :attributes
  defp action_attribute_mode(_action, "upsert_fields"), do: nil
  defp action_attribute_mode(_action, _option), do: :attributes

  defp field_items(root, path, segments, sources, registered_extensions, bindings) do
    with {:ok, module} <- resource_name(root),
         {:ok, segments} <- expression_scope(path, segments) do
      {modules, schemas} = field_inventory(root, module, sources, registered_extensions, bindings)
      expression_field_items(fields_at([module], segments, modules, schemas))
    else
      _ -> []
    end
  end

  defp expression_field_items(fields) do
    for name <- fields |> Map.keys() |> Enum.sort(),
        Identifier.field?(name) and name not in @reserved,
        do: %{label: name, kind: 5, insertText: name}
  end

  defp sort_items(root, path, scope, sources, registered_extensions, bindings) do
    with {:ok, module} <- resource_name(root),
         {:ok, scope} <- expression_scope(path, scope) do
      {modules, schemas} = field_inventory(root, module, sources, registered_extensions, bindings)
      fields = fields_at([module], scope, modules, schemas, :sort)

      for {name, %{section: section, sortable?: true}} <- Enum.sort(fields),
          section != "relationships" do
        text = if Identifier.field?(name), do: name, else: ":" <> Jason.encode!(name)
        %{label: name, kind: 5, insertText: text}
      end
    else
      _ -> []
    end
  end

  def filter_items(
        root,
        path,
        selectors,
        sources,
        registered_extensions,
        bindings,
        segments \\ [],
        visibility \\ :all
      ) do
    with {:ok, module} <- resource_name(root),
         {:ok, scope} <- expression_scope(path, segments) do
      {modules, schemas} = field_inventory(root, module, sources, registered_extensions, bindings)
      filter_scope([module], scope, selectors, modules, schemas, visibility)
    else
      _ -> []
    end
  end

  defp filter_scope(stack, scope, [selector | rest], modules, schemas, visibility) do
    fields = filter_fields(stack, scope, modules, schemas, visibility)

    case Map.get(fields, selector) do
      %{section: "relationships", destination: destination} when is_binary(destination) ->
        new_scope = scope ++ [{:enter, {:path, [selector]}}]
        filter_scope(stack, new_scope, rest, modules, schemas, visibility)

      %{section: section, filterable?: filterable?}
      when section != "relationships" and rest == [] ->
        predicate_items(visibility, filterable?)

      _ ->
        []
    end
  end

  defp filter_scope(stack, scope, [], modules, schemas, visibility) do
    fields = filter_fields(stack, scope, modules, schemas, visibility)

    if map_size(fields) == 0 do
      []
    else
      logical = ~w(and or not is_nil)
      field_items = Enum.map(Map.keys(fields) -- logical, &filter_item(&1, 5))
      Enum.map(logical, &filter_item(&1, 14)) ++ Enum.sort_by(field_items, & &1.label)
    end
  end

  defp filter_fields(stack, scope, modules, schemas, visibility) do
    stack
    |> fields_at(scope, modules, schemas, :filter)
    |> Map.filter(fn {_name, field} ->
      field.filterable? not in [false, "false"] and (visibility == :all or field.public?)
    end)
  end

  defp predicate_items(_visibility, filterable?)
       when filterable? in [:simple_equality, {:symbol, "simple_equality"}],
       do: Enum.map(["eq", "equals"], &filter_item(&1, 14))

  defp predicate_items(visibility, _filterable?) do
    operators =
      for module <- Ash.Filter.builtin_predicate_operators(), do: Atom.to_string(module.name())

    predicates =
      for module <- Ash.Filter.builtin_functions(),
          module.predicate?(),
          visibility == :all or not module.private?(),
          do: Atom.to_string(module.name())

    aliases = Enum.filter(~w(equals not_equals gt gte lt lte), &Ash.Filter.get_operator/1)

    (operators ++ predicates ++ aliases ++ ["not"])
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&filter_item(&1, 14))
  end

  defp filter_item(name, kind) do
    key = if Identifier.field?(name), do: name, else: Jason.encode!(name)
    %{label: name, kind: kind, insertText: key <> ": "}
  end

  defp field_inventory(root, module, sources, registered_extensions, bindings) do
    project = Parser.project_declarations(sources.())

    modules =
      for node <- [root | project],
          {:ok, name} <- [resource_name(node)],
          into: %{module => root},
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

  defp resource_name(_), do: :error

  defp canonical_module_name("Elixir." <> name), do: name
  defp canonical_module_name(name), do: name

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
      module -> fields_for(module, modules, schemas, MapSet.new(), mode)
    end
  end

  defp resource_at([_current, parent | ancestors], [:parent | rest], modules, schemas, mode),
    do: resource_at([parent | ancestors], rest, modules, schemas, mode)

  defp resource_at([_current | _], [:parent | _], _modules, _schemas, _mode), do: nil

  defp resource_at(stack, [{:enter, {:module, :self}} | rest], modules, schemas, mode) do
    # Query scopes change the current resource while __MODULE__ refers to the declaration.
    resource_at([List.last(stack) | stack], rest, modules, schemas, mode)
  end

  defp resource_at(stack, [{:enter, {:module, target}} | rest], modules, schemas, mode),
    do: resource_at([target | stack], rest, modules, schemas, mode)

  defp resource_at(
         [current | _] = stack,
         [{:enter, {:path, path}} | rest],
         modules,
         schemas,
         mode
       ) do
    # Entering a relationship's query scope is separate from sorting through it.
    case related_module(current, path, modules, schemas, :expression) do
      nil -> nil
      destination -> resource_at([destination | stack], rest, modules, schemas, mode)
    end
  end

  defp resource_at([current | _], path, modules, schemas, mode),
    do: related_module(current, path, modules, schemas, mode)

  defp related_module(module, [segment | rest], modules, schemas, mode) do
    case Map.get(fields_for(module, modules, schemas, MapSet.new(), mode), segment) do
      %{sortable?: false} when mode == :sort ->
        nil

      %{destination: destination} when is_binary(destination) ->
        related_module(destination, rest, modules, schemas, mode)

      _ ->
        nil
    end
  end

  defp related_module(module, [], _modules, _schemas, _mode), do: module

  defp fields_for(module, modules, schemas, visited, mode, kind \\ :resource) do
    module = canonical_module_name(module)

    if MapSet.member?(visited, module) do
      %{}
    else
      visited = MapSet.put(visited, module)

      case Map.fetch(modules, module) do
        {:ok, %Node{children: children} = node} when is_list(children) ->
          inherited =
            fragment_fields(Parser.resource_fragments(node), modules, schemas, visited, mode)

          fields_in(children, module, schemas, mode, inherited)

        {:ok, _} ->
          %{}

        :error when kind == :fragment ->
          case Compiled.fragment(module) do
            {:ok, config, attachments} ->
              inherited = fragment_fields(attachments, modules, schemas, visited, mode)
              Map.merge(inherited, Compiled.fragment_fields(config, mode))

            :error ->
              %{}
          end

        :error ->
          Compiled.fields(module, mode)
      end
    end
  end

  defp fragment_fields(fragments, modules, schemas, visited, mode) do
    Enum.reduce(fragments, %{}, fn fragment, fields ->
      Map.merge(fields, fields_for(fragment, modules, schemas, visited, mode, :fragment))
    end)
  end

  defp fields_in(nodes, module, schemas, mode, fields) do
    Enum.reduce(nodes, fields, fn
      %Node{name: "dsl", children: children}, fields when is_list(children) ->
        fields_in(children, module, schemas, mode, fields)

      %Node{name: section, children: children} = node, fields
      when section in @field_sections and is_list(children) ->
        schema = Map.fetch!(schemas, section)
        names = MapSet.put(MapSet.new(Map.keys(schema)), "timestamps")
        node = ResourceSyntax.normalize(node, names)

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

  defp put_field(fields, node, name, "attributes", _args, _module, options, _mode) do
    writable? = option(node, "writable?", options[:writable?][:default]) not in ["false", false]

    Map.put(
      fields,
      name,
      attribute(
        writable?,
        sortable?(node, options),
        public?(node, options),
        filterable?(node, options)
      )
    )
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
       )
       when mode != :expression do
    fields =
      if mode in [:filter, :sort],
        do: Map.put(fields, name, field_info(node, "relationships", args, module, options)),
        else: fields

    if option(node, "define_attribute?", options[:define_attribute?][:default]) in ["true", true] do
      source = field_name(option(node, "source_attribute", nil)) || name <> "_id"
      writable = option(node, "writable?", options[:writable?][:default])
      writable = option(node, "attribute_writable?", writable)
      public = option(node, "attribute_public?", nil)

      public? =
        if public in [nil, "nil"], do: public?(node, options), else: public in ["true", true]

      Map.put_new(
        fields,
        source,
        attribute(writable not in ["false", false], true, public?, true)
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

  defp field_info(node, section, args, module, options) do
    %{
      section: section,
      destination: destination(section, args, module),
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
