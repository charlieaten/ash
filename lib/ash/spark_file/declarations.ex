# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Declarations do
  @moduledoc false

  import Ash.SparkFile, only: [call: 2, error!: 2, module!: 2]

  alias Ash.SparkFile.{
    Behaviors,
    Expression,
    Identifier,
    Literal,
    Parser,
    Parser.Node,
    ResourceReferences,
    ResourceSyntax,
    Signals,
    Types
  }

  require Literal

  @host_call_names for module <- [Kernel, Kernel.SpecialForms],
                       {name, _arity} <- module.__info__(:functions) ++ module.__info__(:macros),
                       into: MapSet.new(),
                       do: Atom.to_string(name)

  @builtin_modules Map.new(
                     [
                       Ash.Resource.Actions.Implementation.Builtins,
                       Ash.Resource.Calculation.Builtins,
                       Ash.Resource.Change.Builtins,
                       Ash.Resource.Preparation.Builtins,
                       Ash.Resource.Validation.Builtins,
                       Ash.Policy.Check.Builtins
                     ],
                     &{inspect(&1), &1}
                   )

  @builtin_callbacks %{
    :change =>
      {Ash.Resource.Change.Builtins,
       %{
         "before_action" => {0, 2},
         "before_transaction" => {0, 2},
         "after_action" => {0, 3},
         "after_transaction" => {0, 3},
         "update_change" => {1, 1}
       }},
    :preparation =>
      {Ash.Resource.Preparation.Builtins, %{"before_action" => {0, 2}, "after_action" => {0, 3}}},
    :policy_check => {Ash.Policy.Check.Builtins, %{"matches" => {1, 2}}}
  }

  @query_build_names [
    "build",
    "Ash.Resource.Preparation.Builtins.build",
    "Elixir.Ash.Resource.Preparation.Builtins.build"
  ]

  @doc false
  def builtin_callback(kind, name) do
    case Map.get(@builtin_callbacks, kind) do
      {module, callbacks} ->
        name =
          name
          |> String.replace_prefix("Elixir.", "")
          |> String.replace_prefix(inspect(module) <> ".", "")

        Map.get(callbacks, name)

      nil ->
        nil
    end
  end

  @implicit_extensions %{
    resource: [
      {Ash.Policy.Authorizer, :authorizers},
      {Ash.Notifier.PubSub, :notifiers},
      {Ash.DataLayer.Ets, :data_layer},
      {Ash.DataLayer.Mnesia, :data_layer}
    ],
    domain: [{Ash.Policy.Authorizer, :authorizers}]
  }

  @hosts %{
    resource: Ash.Resource,
    domain: Ash.Domain,
    typed_struct: Ash.TypedStruct,
    signals: Ash.Signals,
    reactor: Reactor
  }

  def host(scope), do: Map.get(@hosts, scope)

  def use_option_schema(scope) when is_map_key(@hosts, scope), do: @hosts[scope].opt_schema()
  def use_option_schema(_scope), do: []

  def prepare(scope, declarations, bindings, options, check?) do
    host = Map.fetch!(@hosts, scope)
    {use_options, sections} = Enum.split_with(declarations, &(&1.name == "use_options"))

    {options, fragment_sources, diagnostics} =
      Enum.reduce(use_options, {options, %{}, []}, fn node, state ->
        prepare_use_options(node, state, host, bindings, check?)
      end)

    {sections, options, fragment_sources, diagnostics}
  end

  defp prepare_use_options(node, state, host, bindings, check?) do
    node = declaration_options!(node)

    Enum.reduce(node.children, state, fn child, state ->
      key = {child.line, child.column}

      location =
        Map.get(
          node.use_option_locations,
          key,
          {{child.line, child.column, child.end_column}, []}
        )

      prepare_use_option(child, state, host, bindings, check?, location)
    end)
  rescue
    error in Parser.Error ->
      if check? do
        {options, fragments, diagnostics} = state
        {options, fragments, [Ash.SparkFile.compile_error_diagnostic(error) | diagnostics]}
      else
        reraise error, __STACKTRACE__
      end
  end

  defp prepare_use_option(
         node,
         {options, fragment_sources, diagnostics},
         host,
         bindings,
         check?,
         location
       ) do
    {key, value} = use_option!(node, host, bindings)
    updated = put_option!(options, key, value, host, node)
    {range, _members} = location
    validate_literal_use_option!(node, range, host, key, updated[key])

    {updated, provider_diagnostics} =
      if check? do
        recover_use_providers(node, location, host, key, value, options, updated)
      else
        validate_use_extension_dependencies!(node, location, host, key, value)
        {updated, []}
      end

    diagnostics = provider_diagnostics ++ diagnostics

    if key == :fragments do
      tokens = Map.get(node.fragment_reference_tokens, {node.line, node.column}, [])

      tokens =
        if length(tokens) == 1,
          do: List.duplicate(hd(tokens), length(List.wrap(value))),
          else: tokens

      sources =
        value
        |> List.wrap()
        |> Enum.with_index()
        |> Enum.reduce(fragment_sources, fn {module, index}, sources ->
          Map.put_new(sources, module, {node, Enum.at(tokens, index)})
        end)

      {updated, sources, diagnostics}
    else
      {updated, fragment_sources, diagnostics}
    end
  rescue
    error in [Parser.Error, CompileError] ->
      if check? do
        {options, fragment_sources,
         [Ash.SparkFile.compile_error_diagnostic(error, node) | diagnostics]}
      else
        reraise error, __STACKTRACE__
      end
  end

  defp fragment_reference_source(node, {text, {line, column}}) when is_binary(text) do
    %{node | line: line, column: column, end_column: column + Parser.utf16_length(text)}
  end

  defp fragment_reference_source(node, _token), do: node

  def emit(scope, sections, config, options, emitter_extensions, fragment_sources, declaration) do
    host = Map.fetch!(@hosts, scope)
    available = available_extensions(scope, config.extensions)

    {attachments, attachment_diagnostics} =
      validate_fragment_hosts(List.wrap(options[:fragments]), scope, fragment_sources, config)

    fragments = expand_fragments(attachments, scope, config.fragments)

    fragment_diagnostics =
      check_fragment_data_layers(scope, options, attachments, fragments, fragment_sources, config)

    options =
      if Keyword.has_key?(options, :fragments),
        do: Keyword.put(options, :fragments, fragments),
        else: options

    inherited =
      inherited_extensions(scope, fragments, config.fragments) ++
        configured_extensions(host, extensions: emitter_extensions)

    inherited_layer = inherited_data_layer(scope, fragments, config.fragments)
    inherited_layer? = inherited_layer && !Keyword.has_key?(options, :data_layer)

    {options, unresolved} =
      resolve_extensions(
        scope,
        host,
        with_inherited_data_layer(options, inherited_layer),
        available,
        inherited,
        sections
      )

    {sections, extension_diagnostics} =
      check_extensions(sections, unresolved, scope, config.check_declarations?)

    extensions = enabled_extensions(scope, host, options, inherited)
    options = if inherited_layer?, do: Keyword.delete(options, :data_layer), else: options

    {behaviors, registration_errors} = Behaviors.with_extensions(config.behaviors, extensions)

    registration_diagnostics =
      Enum.map(registration_errors, &behavior_registration_diagnostic(&1, declaration, config))

    {top_level_schemas, section_schemas} =
      extensions |> Enum.flat_map(& &1.sections()) |> Enum.split_with(& &1.top_level?)

    top_level_entities =
      Enum.flat_map(top_level_schemas, &section_entities(&1, [&1.name], extensions))

    {sections, syntax_diagnostics} =
      normalize_dsl_options(
        sections,
        visible_sections(top_level_schemas, section_schemas),
        top_level_entities,
        Enum.flat_map(top_level_schemas, & &1.schema),
        extensions,
        [],
        config.check_declarations?
      )

    sections = normalize_resource(scope, sections)

    diagnostics =
      if config.check_declarations? do
        registration_diagnostics ++
          attachment_diagnostics ++
          fragment_diagnostics ++
          extension_diagnostics ++
          syntax_diagnostics ++
          section_diagnostics(host, extensions, sections, config.catalogs) ++
          typed_struct_diagnostics(
            scope,
            sections,
            attachments,
            fragments,
            fragment_sources,
            config
          ) ++
          resource_reference_diagnostics(
            scope,
            sections,
            options,
            fragments,
            config,
            extensions,
            {attachments, fragment_sources}
          )
      else
        []
      end

    body =
      Enum.map(
        sections,
        &emit_node(&1, config.bindings, config.check_declarations?, behaviors)
      )

    body = if diagnostics == [], do: body, else: [diagnostic_form(diagnostics) | body]

    {options, body}
  end

  defp behavior_registration_diagnostic(message, declaration, config) do
    case declaration do
      %Node{} = node when config.check_declarations? ->
        node
        |> Map.take([:file, :line, :column, :end_column])
        |> Map.merge(%{severity: :error, message: message})

      %Node{} = node ->
        error!(node, message)

      nil ->
        raise CompileError, file: "config/config.exs", line: 1, description: message
    end
  end

  defp typed_struct_diagnostics(:typed_struct, sections, attachments, fragments, sources, config) do
    inherited =
      Enum.flat_map(fragments, fn module ->
        case Map.fetch(config.fragments, module) do
          {:ok, %{node: node}} ->
            Types.typed_struct_fields(node.children)

          :error ->
            compiled_typed_struct_fields(module, attachments, sources, config.fragments)
        end
      end)

    Types.typed_struct_field_diagnostics(Types.typed_struct_fields(sections) ++ inherited)
  end

  defp typed_struct_diagnostics(_scope, _sections, _attachments, _fragments, _sources, _config),
    do: []

  defp compiled_typed_struct_fields(module, attachments, sources, fragments) do
    if loaded_fragment?(module, Ash.TypedStruct) do
      attachment =
        Enum.find(attachments, &(module in expand_fragments([&1], :typed_struct, fragments)))

      {node, token} = Map.fetch!(sources, attachment)

      location =
        node
        |> fragment_reference_source(token)
        |> Map.take([:file, :line, :column, :end_column])

      fields = Spark.Dsl.Extension.get_entities(module.spark_dsl_config(), [:typed_struct])
      Enum.map(fields, &{Atom.to_string(&1.name), location})
    else
      []
    end
  end

  defp resource_reference_diagnostics(
         :resource,
         sections,
         options,
         fragments,
         config,
         extensions,
         {attachments, sources}
       ) do
    cond do
      not config.check_resource_references? or config.sections != %{} ->
        []

      options[:of] ->
        ResourceReferences.local_pipeline_warnings(sections)

      true ->
        ResourceReferences.diagnostics(
          sections,
          fragments,
          config.fragments,
          extensions,
          config.catalogs.types,
          options[:data_layer],
          {config.resource_module,
           &fragment_attachment_source(&1, attachments, sources, config.fragments)}
        )
    end
  end

  defp resource_reference_diagnostics(
         _scope,
         _sections,
         _options,
         _fragments,
         _config,
         _extensions,
         _sources
       ),
       do: []

  def fragment_attachment_locations(fragments, attachments, sources, known) do
    for module <- fragments,
        source = fragment_attachment_source(module, attachments, sources, known) do
      {module, Map.take(source, [:file, :line, :column, :end_column])}
    end
  end

  defp fragment_attachment_source(module, attachments, sources, known) do
    attachment = Enum.find(attachments, &(module in expand_fragments([&1], :resource, known)))

    nested =
      case Map.get(known, attachment) do
        %{attachments: children, fragment_sources: sources} when attachment != module ->
          fragment_attachment_source(module, children, sources, known)

        _ ->
          nil
      end

    nested ||
      case Map.get(sources, attachment) do
        {node, token} -> fragment_reference_source(node, token)
        nil -> nil
      end
  end

  defp normalize_resource(:resource, sections),
    do: Enum.map(sections, &ResourceSyntax.normalize/1)

  defp normalize_resource(_scope, sections), do: sections

  @doc false
  def visible_sections(top_level, named) do
    Enum.map(named, &{&1, []}) ++
      Enum.flat_map(top_level, fn section ->
        Enum.map(section.sections, &{&1, [section.name]})
      end)
  end

  defp normalize_dsl_options(nodes, sections, entities, schema, extensions, path, check?) do
    recursive = recursive_entities(entities)

    Enum.flat_map_reduce(nodes, [], fn node, diagnostics ->
      {nodes, errors} =
        case Enum.filter(sections, fn {section, _} ->
               Atom.to_string(section.name) == node.name
             end) do
          [] ->
            normalize_entity(node, entities, recursive, check?, schema, path, [schema])

          matching ->
            normalize_section(node, matching, extensions, check?)
        end

      {nodes, errors ++ diagnostics}
    end)
  end

  defp normalize_section(node, matching, extensions, check?) do
    Parser.validate_bare_declaration!(node)

    if !(node.arguments == [] and is_list(node.children)) do
      Parser.error!(
        node.file,
        List.first(node.argument_tokens) || {node.line, node.column, node.end_column},
        "write the '#{node.name}' section as a 'do' and 'end' block"
      )
    end

    {first, prefix} = hd(matching)

    nested_sections =
      Enum.flat_map(matching, fn {section, prefix} ->
        Enum.map(section.sections, &{&1, prefix ++ [section.name]})
      end)

    nested_entities =
      Enum.flat_map(matching, fn {section, prefix} ->
        section_entities(section, prefix ++ [section.name], extensions)
      end)

    {children, errors} =
      normalize_dsl_options(
        node.children,
        nested_sections,
        nested_entities,
        Enum.flat_map(matching, fn {section, _} -> section.schema end),
        extensions,
        prefix ++ [first.name],
        check?
      )

    {[%{node | children: children}], errors}
  rescue
    error in Parser.Error ->
      if check? do
        {[], [Ash.SparkFile.compile_error_diagnostic(error)]}
      else
        reraise error, __STACKTRACE__
      end
  end

  defp normalize_entity(
         %Node{children: children} = node,
         entities,
         recursive,
         check?,
         schema,
         path,
         behavior_schemas
       ) do
    matching = Enum.filter(entities, &(Atom.to_string(&1.name) == node.name))

    if matching == [] do
      validate_setter_syntax!(node, schema)

      if !schema_member?(schema, node.name) && MapSet.member?(@host_call_names, node.name) do
        host_call_error!(node, node.name)
      end

      if path == [:attributes] and !schema_member?(schema, node.name) do
        ResourceSyntax.reject_attribute_shorthand!(node)
      end
    else
      Parser.validate_bare_declaration!(node)
      validate_entity_options!(node, matching)
      validate_entity_paths!(node, matching)
      validate_entity_atoms!(node, matching)
    end

    schema_types =
      case matching do
        [] -> Behaviors.setter_schema_types(behavior_schemas, node.name)
        _ -> Behaviors.entity_schema_types(matching)
      end

    node = %{node | schema_types: schema_types}

    if matching != [] and is_list(children) do
      {nested, recursive} = nested_entities(matching, recursive)
      setter_schema = entity_setter_schema(matching)
      behavior_schemas = Enum.map(matching, & &1.schema)

      {children, diagnostics} =
        Enum.flat_map_reduce(children, [], fn child, diagnostics ->
          {nodes, errors} =
            normalize_entity(
              child,
              nested,
              recursive,
              check?,
              setter_schema,
              [],
              behavior_schemas
            )

          {nodes, errors ++ diagnostics}
        end)

      {[%{node | children: children}], diagnostics}
    else
      {[node], []}
    end
  rescue
    error in Parser.Error ->
      if check? do
        {[], [Ash.SparkFile.compile_error_diagnostic(error)]}
      else
        reraise error, __STACKTRACE__
      end
  end

  defp validate_entity_options!(node, [%{name: name} = entity | _]) do
    max_positional = length(Spark.Dsl.Entity.arg_names(entity))

    {positional, options} =
      node.arguments
      |> Enum.split_while(&(not match?({:option, _, _}, &1)))

    positional_count = min(length(positional), max_positional)

    positional_count =
      if positional_count == max_positional &&
           wrapped_optional_options?(entity, Enum.at(positional, positional_count - 1)) do
        positional_count - 1
      else
        positional_count
      end

    options = Enum.drop(positional, positional_count) ++ options

    cond do
      invalid = Enum.find_index(options, &(not match?({:option, _, _}, &1))) ->
        Parser.error!(
          node.file,
          Enum.at(node.argument_tokens, positional_count + invalid),
          "write #{name} options as comma-separated keywords"
        )

      node.unseparated_argument ->
        Parser.error!(
          node.file,
          node.unseparated_argument,
          "separate #{name} arguments with commas"
        )

      node.block_opener && options != [] ->
        Parser.error!(node.file, node.block_opener, "put #{name} options inside the 'do' block")

      true ->
        :ok
    end
  end

  defp validate_entity_atoms!(node, entities) do
    for {value, index} <- Enum.with_index(node.arguments),
        bare = bare_declaration_atom(value),
        Enum.all?(entities, &explicit_atom_argument?(&1, index)) do
      reject_bare_atom!(node, index, bare)
    end
  end

  defp reject_bare_atom!(node, index, bare) do
    Parser.error!(
      node.file,
      Enum.at(node.argument_tokens, index) || {node.line, node.column, node.end_column},
      "write declaration atoms with a leading colon, for example :#{bare}"
    )
  end

  defp explicit_atom_argument?(entity, index) do
    key = Enum.at(Spark.Dsl.Entity.arg_names(entity), index)
    type = entity.schema[key][:type]

    (key == :name && type == :atom) ||
      (key in [:type, :returns] && type in [Ash.OptionsHelpers.ash_type(), :module])
  end

  defp bare_declaration_atom(value)
       when is_binary(value) and value not in ["nil", "true", "false"] do
    if Identifier.field?(value), do: value
  end

  defp bare_declaration_atom({:tuple, [array, value]})
       when array in ["array", {:symbol, "array"}],
       do: bare_declaration_atom(array) || bare_declaration_atom(value)

  defp bare_declaration_atom(_value), do: nil

  defp validate_entity_paths!(node, [%{target: Ash.Resource.Aggregate} | _]),
    do: validate_path_argument!(node, 1)

  defp validate_entity_paths!(node, [%{target: Ash.Resource.Aggregate.JoinFilter} | _]),
    do: validate_path_argument!(node, 0)

  defp validate_entity_paths!(node, [%{target: target} | _])
       when target in [Ash.Resource.Relationships.HasOne, Ash.Resource.Relationships.HasMany] do
    for {{:option, "through", path}, index} <- Enum.with_index(node.arguments) do
      validate_path!(path, node, index)
    end

    for %Node{name: "through"} = option <- node.children || [] do
      validate_path_argument!(option, 0)
    end
  end

  defp validate_entity_paths!(_node, _entities), do: :ok

  defp validate_path_argument!(node, index),
    do: validate_path!(Enum.at(node.arguments, index), node, index)

  defp validate_path!(path, node, index) when is_binary(path) do
    case String.split(path, ".") do
      [_, _ | _] = parts ->
        if Enum.all?(parts, &Identifier.field?/1) do
          example = Enum.map_join(parts, ", ", &(":" <> &1))

          Parser.error!(
            node.file,
            Enum.at(node.argument_tokens, index) || {node.line, node.column, node.end_column},
            "write the relationship path as a list, for example [#{example}]"
          )
        end

      _ ->
        :ok
    end
  end

  defp validate_path!(_path, _node, _index), do: :ok

  defp entity_setter_schema(entities), do: Enum.flat_map(entities, & &1.schema)

  defp validate_setter_syntax!(node, schema) do
    if node.call_opener && schema_member?(schema, node.name) do
      Parser.error!(
        node.file,
        node.call_opener,
        "write the '#{node.name}' option without parentheses"
      )
    end
  end

  # A publication topic can be a list, but it cannot be a keyword list.
  defp wrapped_optional_options?(%{target: Ash.Notifier.PubSub.Publication}, [{:option, _, _} | _]),
       do: true

  defp wrapped_optional_options?(%{target: target}, value)
       when target in [Ash.Resource.Actions.Action, Ash.Resource.Calculation],
       do: is_list(value)

  defp wrapped_optional_options?(_entity, _value), do: false

  @doc false
  def use_option_range(node, name) do
    node
    |> declaration_options!()
    |> Map.fetch!(:children)
    |> Enum.reverse()
    |> Enum.find_value(fn child ->
      if child.name == name do
        case Map.get(node.use_option_locations, {child.line, child.column}) do
          {range, _members} -> range
          nil -> nil
        end
      end
    end)
  rescue
    _ in Parser.Error -> nil
  end

  defp declaration_options!(node) do
    Parser.validate_bare_declaration!(node)

    cond do
      node.arguments == [] && is_list(node.children) ->
        node

      node.block_opener && node.arguments != [] ->
        Parser.error!(
          node.file,
          node.block_opener,
          "put #{node.name} options inside the 'do' block"
        )

      node.arguments != [] && Enum.all?(node.arguments, &match?({:option, _, _}, &1)) ->
        children =
          for {{:option, key, value}, index} <- Enum.with_index(node.arguments) do
            name = option_key(key)

            {_, line, column, end_column} =
              Enum.at(
                node.option_locations,
                index,
                {name, node.line, node.column, node.end_column}
              )

            %Node{
              name: name,
              arguments: [value],
              file: node.file,
              line: line,
              column: column,
              end_column: end_column,
              fragment_reference_tokens: node.fragment_reference_tokens,
              inline_call?: node.inline_call?
            }
          end

        %{node | arguments: [], children: children}

      true ->
        location = Enum.at(node.argument_tokens, 0) || {node.line, node.column, node.end_column}

        Parser.error!(
          node.file,
          location,
          "write #{node.name} options as keywords or a 'do' and 'end' block"
        )
    end
  end

  defp section_diagnostics(host, extensions, nodes, catalogs) do
    sections = Enum.flat_map(extensions, & &1.sections())

    global_imports =
      [Kernel, Kernel.SpecialForms, host | Enum.flat_map(extensions, & &1.module_imports())]
      |> imported_names()

    {top_level, blocks} =
      sections
      |> section_declarations(nodes, [])
      |> Enum.split_with(fn
        {%{top_level?: true}, [_], ^nodes} -> true
        _ -> false
      end)

    top_level = top_level_diagnostics(nodes, top_level, extensions, global_imports, catalogs)

    nested =
      blocks
      |> Enum.group_by(fn {_section, path, children} -> {path, children} end, &elem(&1, 0))
      |> Enum.flat_map(fn {{path, children}, candidates} ->
        imports = section_imports(sections, path, global_imports)

        entities =
          Enum.flat_map(candidates, fn section ->
            section_entities(section, path, extensions)
          end)

        recursive = recursive_entities(entities)

        Enum.flat_map(children, fn node ->
          case Enum.filter(entities, &(Atom.to_string(&1.name) == node.name)) do
            [] ->
              case section_entry_kind(candidates, imports, node.name) do
                :declaration -> []
                :option -> setter_diagnostics(node, List.last(path), "section")
                nil -> [unknown_declaration(node, List.last(path), "section")]
              end

            matching ->
              entity_diagnostics(node, matching, imports, recursive, catalogs)
          end
        end)
      end)

    Enum.uniq(top_level ++ nested)
  end

  defp section_entry_kind(sections, imports, name) do
    cond do
      MapSet.member?(imports, name) ||
          Enum.any?(sections, fn section ->
            Enum.any?(section.sections, &(Atom.to_string(&1.name) == name))
          end) ->
        :declaration

      Enum.any?(sections, &schema_member?(&1.schema, name)) ->
        :option

      true ->
        nil
    end
  end

  defp top_level_diagnostics(nodes, sections, extensions, global_imports, catalogs) do
    entries =
      Enum.flat_map(sections, fn {section, path, _} ->
        imports = MapSet.union(global_imports, imported_names(section.imports))
        entities = section_entities(section, path, extensions)
        recursive = recursive_entities(entities)
        Enum.map(entities, &{&1, imports, recursive})
      end)
      |> Enum.group_by(fn {entity, _imports, _recursive} -> Atom.to_string(entity.name) end)

    Enum.flat_map(nodes, fn node ->
      case Map.get(entries, node.name) do
        nil ->
          []

        matches ->
          entities = Enum.map(matches, &elem(&1, 0))

          imports =
            Enum.reduce(matches, global_imports, fn {_entity, imports, _recursive}, merged ->
              MapSet.union(imports, merged)
            end)

          recursive = matches |> Enum.flat_map(&elem(&1, 2)) |> Enum.uniq()
          entity_diagnostics(node, entities, imports, recursive, catalogs)
      end
    end)
  end

  defp entity_diagnostics(node, entities, imports, recursive, catalogs) do
    typed = Enum.filter(entities, &Keyword.has_key?(&1.schema, :constraints))

    option_diagnostics(node, entities) ++
      Types.diagnostics(node, typed, catalogs.types) ++
      Signals.diagnostics(node, entities, catalogs.signals) ++
      entity_block_diagnostics(node, entities, imports, recursive, catalogs)
  end

  defp option_diagnostics(node, entities) do
    locations = node.option_locations ++ trailing_entity_options(node, entities)

    for {key, line, column, end_column} <- locations,
        key = option_key(key),
        key != "do",
        !Enum.any?(entities, fn entity ->
          schema_member?(entity.schema, key) || schema_member?(entity.entities, key)
        end) do
      %{
        file: node.file,
        line: line,
        column: column,
        end_column: end_column,
        severity: :error,
        message: "Unknown option '#{key}' on the '#{node.name}' declaration"
      }
    end
  end

  defp trailing_entity_options(
         %Node{option_locations: [], children: nil, trailing_keyword_locations: [_ | _]} = node,
         entities
       ) do
    count = length(node.arguments)

    if Enum.all?(entities, &entity_options_argument?(&1, count)),
      do: node.trailing_keyword_locations,
      else: []
  end

  defp trailing_entity_options(_node, _entities), do: []

  @doc false
  def entity_options_argument?(entity, count) do
    names = Spark.Dsl.Entity.arg_names(entity)
    required = Spark.Dsl.Entity.required_arg_names(entity)

    # When the options argument defaults to nil, Spark moves a trailing
    # keyword list out of the last occupied positional slot if the entity
    # has options or nested entities beyond its positional schema.
    count == length(names) + 1 ||
      (count >= length(required) && count <= length(names) &&
         (Keyword.drop(entity.schema, names) != [] || entity.entities != []))
  end

  defp option_key({kind, key}) when kind in [:symbol, :string], do: key
  defp option_key(key), do: key

  defp entity_block_diagnostics(
         %Node{children: children} = node,
         entities,
         imports,
         recursive,
         catalogs
       )
       when is_list(children) do
    imports =
      Enum.reduce(entities, imports, fn entity, imports ->
        MapSet.union(imports, imported_names(entity.imports))
      end)

    {nested, recursive} = nested_entities(entities, recursive)

    Enum.flat_map(children, fn child ->
      case Enum.filter(nested, &(Atom.to_string(&1.name) == child.name)) do
        [] ->
          cond do
            MapSet.member?(imports, child.name) ->
              []

            Enum.any?(entities, &schema_member?(&1.schema, child.name)) ->
              setter_diagnostics(child, node.name, "block")

            true ->
              [unknown_declaration(child, node.name, "block")]
          end

        matching ->
          entity_diagnostics(child, matching, imports, recursive, catalogs)
      end
    end)
  end

  defp entity_block_diagnostics(_node, _entities, _imports, _recursive, _catalogs), do: []

  def recursive_entities(entities), do: Enum.filter(entities, & &1.recursive_as)

  def nested_entities(entities, recursive) do
    recursive = Enum.uniq(recursive_entities(entities) ++ recursive)

    nested =
      Enum.flat_map(entities, fn entity ->
        siblings = Enum.filter(recursive, &Keyword.has_key?(entity.entities, &1.recursive_as))
        Enum.concat(Keyword.values(entity.entities)) ++ siblings
      end)

    {Enum.uniq(nested), recursive}
  end

  defp setter_diagnostics(node, name, kind) do
    {positional, options} =
      Enum.split_while(node.arguments, &(not match?({:option, _, _}, &1)))

    count = length(positional) + if(options == [] && is_nil(node.children), do: 0, else: 1)

    if count == 1 do
      []
    else
      [
        %{
          file: node.file,
          line: node.line,
          column: node.column,
          end_column: node.end_column,
          severity: :error,
          message:
            "Option '#{node.name}' in the '#{name}' #{kind} expects one value, got #{count}"
        }
      ]
    end
  end

  defp unknown_declaration(node, name, kind) do
    %{
      file: node.file,
      line: node.line,
      column: node.column,
      end_column: node.end_column,
      severity: :error,
      message: "Unknown declaration '#{node.name}' in the '#{name}' #{kind}"
    }
  end

  defp section_imports(sections, [name | rest], imports) do
    Enum.reduce(sections, imports, fn
      %{name: ^name} = section, imports ->
        imports = MapSet.union(imports, imported_names(section.imports))
        section_imports(section.sections, rest, imports)

      _, imports ->
        imports
    end)
  end

  defp section_imports(_sections, [], imports), do: imports

  defp imported_names(modules) do
    for module <- Enum.uniq(modules),
        Code.ensure_loaded?(module),
        function_exported?(module, :__info__, 1),
        {name, _arity} <- module.__info__(:functions) ++ module.__info__(:macros),
        into: MapSet.new() do
      Atom.to_string(name)
    end
  end

  def section_entities(section, path, extensions),
    do: section.entities ++ patched_entities(extensions, section, path)

  def completion_extensions(scope, registered, roots, project, bindings, mode \\ :discoverable) do
    with {:ok, host} <- Map.fetch(@hosts, scope) do
      {options, inherited, inherited_layer} =
        completion_extension_inputs(scope, host, roots, project, registered, bindings)

      extra = Enum.flat_map(options, &configured_extensions(host, &1))

      candidates =
        active_extensions(scope, host, []) ++
          Enum.map(Map.get(@implicit_extensions, scope, []), &elem(&1, 0)) ++
          available_extensions(scope, registered)

      {selected, data_layer} =
        if mode == :selected do
          selected_extensions(scope, host, options, registered, inherited, inherited_layer, roots)
        else
          {[], nil}
        end

      available =
        for extension <- candidates,
            [_ | _] = family <- [extension_family(extension)],
            not (not is_nil(data_layer) and extension not in selected and
                   extension_kinds(host, extension) == [:data_layer]),
            candidate <- family,
            do: candidate

      available = Enum.uniq(Enum.filter(extra ++ inherited ++ available, &extension_module?/1))
      if mode == :selected, do: {selected, available}, else: available
    else
      :error -> if mode == :selected, do: {[], []}, else: []
    end
  end

  def completion_data_layer(node, project, registered, bindings) do
    {options, inherited, inherited_layer} =
      completion_extension_inputs(:resource, Ash.Resource, [node], project, registered, bindings)

    {_, data_layer} =
      selected_extensions(
        :resource,
        Ash.Resource,
        options,
        registered,
        inherited,
        inherited_layer,
        [node]
      )

    data_layer
  end

  defp completion_extension_inputs(scope, host, roots, project, registered, bindings) do
    options = Enum.map(roots, &completion_options(&1, host, bindings))
    attachments = Enum.flat_map(options, &List.wrap(&1[:fragments]))

    if attachments == [] do
      {options, [], nil}
    else
      known = completion_fragments(attachments, scope, host, project, registered, bindings)
      fragments = expand_fragments(attachments, scope, known)

      {options, inherited_extensions(scope, fragments, known),
       inherited_data_layer(scope, fragments, known)}
    end
  end

  defp selected_extensions(scope, host, options, registered, inherited, inherited_layer, roots) do
    many = [:extensions | host.many_extension_kinds()]

    options =
      Enum.reduce(Enum.reverse(options), [], fn options, acc ->
        Keyword.merge(acc, options, fn key, left, right ->
          if key in many, do: Enum.uniq(List.wrap(left) ++ List.wrap(right)), else: right
        end)
      end)

    options = with_inherited_data_layer(options, inherited_layer)
    resolved = completion_extension_options(scope, host, options, registered, inherited, roots)
    {enabled_extensions(scope, host, resolved, inherited), resolved[:data_layer]}
  end

  defp completion_extension_options(scope, host, options, registered, inherited, roots) do
    declarations =
      roots
      |> Enum.flat_map(&completion_declarations(&1.children))
      |> Enum.reject(fn node ->
        node.name == "use_options" or (scope == :resource and node.name in ["storage", "domain"])
      end)

    {resolved, _pending} =
      resolve_extensions(
        scope,
        host,
        options,
        available_extensions(scope, registered),
        inherited,
        declarations
      )

    resolved
  rescue
    _ in [CompileError, Parser.Error] -> options
  end

  defp completion_declarations(nodes) do
    Enum.flat_map(nodes || [], fn
      %Node{name: "dsl", children: children} -> completion_declarations(children)
      node -> [node]
    end)
  end

  defp available_extensions(scope, registered), do: Keyword.get(registered, scope, [])

  defp completion_fragments(attachments, scope, host, project, registered, bindings) do
    fragments =
      for %Node{name: "fragment", arguments: [name, "for", target]} = node <- project,
          is_binary(name) and target == Atom.to_string(scope),
          into: %{},
          do: {Module.concat([name]), node}

    context = %{
      scope: scope,
      host: host,
      fragments: fragments,
      registered: registered,
      bindings: bindings
    }

    {resolved, _seen} =
      Enum.reduce(attachments, {%{}, MapSet.new()}, &resolve_completion_fragment(&1, &2, context))

    resolved
  end

  defp resolve_completion_fragment(module, {resolved, seen} = acc, context) do
    if MapSet.member?(seen, module) do
      acc
    else
      acc = {resolved, MapSet.put(seen, module)}

      case Map.fetch(context.fragments, module) do
        {:ok, node} ->
          resolve_source_fragment(module, node, acc, context)

        :error ->
          module
          |> loaded_fragment_attachments(context.host)
          |> Enum.reduce(acc, &resolve_completion_fragment(&1, &2, context))
      end
    end
  end

  defp resolve_source_fragment(module, node, acc, context) do
    %{scope: scope, host: host, registered: registered, bindings: bindings} = context
    options = completion_options(node, host, bindings)
    attachments = List.wrap(options[:fragments])

    {resolved, seen} =
      Enum.reduce(attachments, acc, &resolve_completion_fragment(&1, &2, context))

    fragments = expand_fragments(attachments, scope, resolved)
    inherited = inherited_extensions(scope, fragments, resolved)
    inherited_layer = inherited_data_layer(scope, fragments, resolved)

    effective_options =
      options
      |> with_inherited_data_layer(inherited_layer)
      |> then(&completion_extension_options(scope, host, &1, registered, inherited, [node]))

    options =
      if inherited_layer && !Keyword.has_key?(options, :data_layer),
        do: Keyword.delete(effective_options, :data_layer),
        else: effective_options

    extensions = Enum.uniq(configured_extensions(host, options) ++ inherited)

    {Map.put(resolved, module, %{
       scope: scope,
       attachments: attachments,
       extensions: extensions,
       options: options
     }), seen}
  end

  defp completion_options(%Node{children: children}, host, bindings) when is_list(children) do
    completion_options(children, host, bindings, [])
  end

  defp completion_options(_node, _host, _bindings), do: []

  defp completion_options(children, host, bindings, options) do
    Enum.reduce(children, options, fn
      %Node{name: "dsl", children: nested}, options when is_list(nested) ->
        completion_options(nested, host, bindings, options)

      %Node{name: "storage", arguments: [storage], children: nil}, options
      when host == Ash.Resource ->
        case Ash.SparkFile.storage_data_layer(storage) do
          {:ok, layer} -> Keyword.put(options, :data_layer, layer)
          :error -> options
        end

      %Node{name: "use_options"} = node, options ->
        completion_use_options(node, host, bindings, options)

      _, options ->
        options
    end)
  end

  defp completion_use_options(node, host, bindings, options) do
    node = declaration_options!(node)

    Enum.reduce(node.children, options, &completion_option(&1, host, bindings, &2))
  rescue
    _ in Parser.Error -> options
  end

  defp completion_option(child, host, bindings, options) do
    {key, value} = use_option!(child, host, bindings)
    put_option!(options, key, value, host, child)
  rescue
    _ in [CompileError, Parser.Error] -> options
  end

  defp validate_fragment_hosts(attachments, scope, sources, config) do
    Enum.flat_map_reduce(attachments, [], fn module, diagnostics ->
      case fragment_attachment_error(module, scope, config) do
        nil ->
          {[module], diagnostics}

        message ->
          {option, token} = Map.fetch!(sources, module)
          node = fragment_reference_source(option, token)

          if config.check_declarations? do
            diagnostic = %{
              file: node.file,
              line: node.line,
              column: node.column,
              end_column: node.end_column,
              severity: :error,
              message: message
            }

            {[], [diagnostic | diagnostics]}
          else
            Parser.error!(node.file, {node.line, node.column, node.end_column}, message)
          end
      end
    end)
  end

  defp fragment_attachment_error(module, scope, config) when is_atom(module) do
    case Map.get_lazy(config.fragment_hosts, module, fn -> native_fragment_host(module) end) do
      {:fragment, ^scope} ->
        nil

      {:fragment, other} ->
        "#{inspect(module)} is a #{other} fragment and cannot attach to #{scope}."

      :not_fragment ->
        "#{inspect(module)} is a module, but it is not a Spark fragment."

      :unloaded ->
        # Generation runs before Mix compiles native modules in the same project.
        if config.check_unresolved_fragments? and
             not MapSet.member?(config.partially_parsed_modules, module) do
          "Unknown #{scope} fragment #{inspect(module)}."
        end
    end
  end

  defp fragment_attachment_error(value, scope, _config),
    do: "Expected a #{scope} fragment module, got #{inspect(value)}."

  defp native_fragment_host(module) do
    cond do
      not Code.ensure_loaded?(module) ->
        :unloaded

      not function_exported?(module, :__info__, 1) ->
        :not_fragment

      true ->
        case module.__info__(:attributes)[:spark_fragment_of] do
          [host] ->
            scope =
              Enum.find_value(@hosts, host, fn {scope, native} -> if native == host, do: scope end)

            {:fragment, scope}

          _ ->
            :not_fragment
        end
    end
  end

  defp expand_fragments(fragments, scope, known) do
    host = Map.fetch!(@hosts, scope)

    fragment_order(fragments, fn module ->
      case Map.fetch(known, module) do
        {:ok, %{scope: ^scope, attachments: attachments}} -> attachments
        {:ok, _other_scope} -> []
        :error -> loaded_fragment_attachments(module, host)
      end
    end)
  end

  @doc false
  def fragment_order(fragments, attachments) do
    {expanded, _seen} = collect_fragments(List.wrap(fragments), {[], MapSet.new()}, attachments)
    Enum.reverse(expanded)
  end

  defp collect_fragments(fragments, acc, attachments) do
    Enum.reduce(fragments, acc, fn module, {expanded, seen} = acc ->
      if MapSet.member?(seen, module) do
        acc
      else
        collect_fragments(
          attachments.(module),
          {[module | expanded], MapSet.put(seen, module)},
          attachments
        )
      end
    end)
  end

  @doc false
  def loaded_fragment_attachments(module, host) do
    if loaded_fragment?(module, host) &&
         function_exported?(module, :__ash_spark_fragment_attachments__, 0) do
      module.__ash_spark_fragment_attachments__()
    else
      []
    end
  end

  def type_options!(%Node{arguments: [_module | args]} = declaration, required, keys, bindings) do
    node =
      declaration_options!(%{
        declaration
        | arguments: args,
          argument_tokens: Enum.drop(declaration.argument_tokens, 1)
      })

    options =
      Enum.map(node.children, fn
        %Node{name: name, arguments: [value], children: nil} = node ->
          validate_setter_syntax!(node, Enum.map(keys, &{&1, []}))
          key = identifier!(node, name)

          if key not in keys do
            Parser.error!(
              node.file,
              {node.line, node.column, node.end_column},
              "unknown #{declaration.name} option '#{name}'"
            )
          end

          if key == :subtype_of do
            if bare = bare_declaration_atom(value), do: reject_bare_atom!(node, 0, bare)
          end

          {key, section_value!(value, node, bindings)}

        node ->
          error!(node, "expected a #{declaration.name} option and one value")
      end)

    if !Keyword.has_key?(options, required),
      do: error!(declaration, "#{declaration.name} requires a '#{required}' option")

    if length(Keyword.keys(options)) != length(Enum.uniq(Keyword.keys(options))),
      do: error!(declaration, "duplicate #{declaration.name} option")

    options
  end

  defp use_option!(%Node{name: name, arguments: [value], children: nil} = node, host, bindings) do
    name = identifier!(node, name)
    kinds = host.single_extension_kinds() ++ host.many_extension_kinds()

    if !(name in [:extensions, :fragments | kinds] or Keyword.has_key?(host.opt_schema(), name)) do
      Parser.error!(
        node.file,
        {node.line, node.column, node.end_column},
        "unknown Ash use option #{inspect(name)}"
      )
    end

    validate_setter_syntax!(node, [{name, []}])
    {name, section_value!(value, node, bindings)}
  end

  defp use_option!(node, _scope, _bindings),
    do: error!(node, "expected an Ash use option and one value")

  defp validate_literal_use_option!(node, location, host, key, value) do
    schema = host.opt_schema()

    if Keyword.has_key?(schema, key) do
      case builtin_option_error(schema, key, value) do
        {:value, message} ->
          range = location || {node.line, node.column, node.end_column}
          Parser.error!(node.file, range, message)

        _ ->
          :ok
      end
    end
  end

  defp recover_use_providers(node, {range, members}, host, key, value, previous, updated) do
    behaviour = use_provider_behaviour(host, key)

    if behaviour do
      {valid, diagnostics} =
        value
        |> List.wrap()
        |> Enum.with_index()
        |> Enum.map(fn {module, index} ->
          {module, index, use_provider_issue(module, key, behaviour)}
        end)
        |> Enum.split_with(&is_nil(elem(&1, 2)))

      diagnostics =
        for {_module, index, {severity, message}} <- diagnostics do
          {line, column, end_column} = Enum.at(members, index) || range

          %{
            file: node.file,
            line: line,
            column: column,
            end_column: end_column,
            severity: severity,
            message: message
          }
        end

      options =
        case diagnostics do
          [] ->
            updated

          _ when is_list(value) ->
            put_option!(previous, key, Enum.map(valid, &elem(&1, 0)), host, node)

          _ ->
            previous
        end

      {options, diagnostics}
    else
      {updated, []}
    end
  end

  defp validate_use_extension_dependencies!(node, {range, members}, host, key, value) do
    if key != :simple_notifiers and use_provider_behaviour(host, key) do
      for {module, index} <- Enum.with_index(List.wrap(value)),
          message = missing_use_extension_message(module) do
        Parser.error!(node.file, Enum.at(members, index) || range, message)
      end
    end
  end

  defp use_provider_behaviour(host, key) do
    if key in [
         :extensions,
         :simple_notifiers | host.single_extension_kinds() ++ host.many_extension_kinds()
       ] do
      extension_behaviour(host.opt_schema()[key][:type])
    end
  end

  defp use_provider_issue(:embedded, :data_layer, _behaviour), do: nil

  defp use_provider_issue(module, key, behaviour) when is_atom(module) and not is_nil(module) do
    cond do
      not Code.ensure_loaded?(module) ->
        {:error, "Provider #{inspect(module)} for #{inspect(key)} is unavailable."}

      message = key != :simple_notifiers && missing_use_extension_message(module) ->
        {:error, message}

      Spark.implements_behaviour?(module, behaviour) ->
        nil

      key == :data_layer and function_exported?(module, :can?, 2) ->
        nil

      true ->
        severity = if key in [:extensions, :data_layer], do: :error, else: :warning

        {severity,
         "Provider #{inspect(module)} for #{inspect(key)} must implement #{inspect(behaviour)}."}
    end
  end

  defp use_provider_issue(_value, _key, _behaviour), do: nil

  defp missing_use_extension_message(module) do
    if extension_module?(module) do
      case Enum.reject(module.add_extensions(), &extension_module?/1) do
        [] ->
          nil

        missing ->
          names = Enum.map_join(missing, ", ", &inspect/1)
          "Extension #{inspect(module)} requires unavailable Spark extensions: #{names}"
      end
    end
  end

  defp section_value!(value, %Node{inline_call?: true} = node, bindings),
    do: call_arg!(value, node, bindings)

  defp section_value!(value, node, bindings), do: value!(value, node, bindings)

  defp put_option!(options, key, value, host, node) do
    if key in host.single_extension_kinds() && Keyword.has_key?(options, key) &&
         options[key] != value do
      error!(node, "conflicting #{key} options: #{inspect(options[key])} and #{inspect(value)}")
    end

    if key in [:extensions, :fragments | host.many_extension_kinds()] do
      Keyword.update(options, key, value, &Enum.uniq(List.wrap(&1) ++ List.wrap(value)))
    else
      Keyword.put(options, key, value)
    end
  end

  defp resolve_extensions(scope, host, options, available, inherited, declarations) do
    candidates =
      Enum.uniq_by(
        Map.get(@implicit_extensions, scope, []) ++ Enum.map(available, &{&1, nil}),
        &elem(&1, 0)
      )

    patches = registered_patches(available)

    resolve_extensions(scope, host, options, inherited, declarations, candidates, patches)
  end

  # A later declaration can select an extension needed by an earlier section
  # or patch. Revisit unresolved declarations after each round of activations.
  defp resolve_extensions(scope, host, options, inherited, declarations, candidates, patches) do
    {updated, pending} =
      Enum.reduce(declarations, {options, []}, fn node, {options, pending} = state ->
        extensions = enabled_extensions(scope, host, options, inherited)

        if section_available?(extensions, node.name) do
          state
        else
          matching = section_providers(candidates, extensions, node.name)
          activate_provider(host, node, "section", matching, {options, pending})
        end
      end)
      |> discover_patches(scope, host, inherited, declarations, patches)

    if updated == options do
      {updated, pending}
    else
      resolve_extensions(scope, host, updated, inherited, declarations, candidates, patches)
    end
  end

  defp check_extensions(declarations, [], _scope, _check?), do: {declarations, []}

  defp check_extensions(_declarations, unresolved, scope, false) do
    {node, kind, candidates} = List.last(unresolved)

    Parser.error!(
      node.file,
      {node.line, node.column, node.end_column},
      unresolved_extension_message(node, scope, kind, candidates)
    )
  end

  defp check_extensions(declarations, unresolved, scope, true) do
    invalid = MapSet.new(unresolved, fn {node, _, _} -> declaration_location(node) end)

    diagnostics =
      for {node, kind, candidates} <- unresolved do
        %{
          file: node.file,
          line: node.line,
          column: node.column,
          end_column: node.end_column,
          severity: :error,
          message: unresolved_extension_message(node, scope, kind, candidates)
        }
      end

    {remove_unresolved(declarations, invalid), Enum.uniq(diagnostics)}
  end

  defp declaration_location(node), do: {node.file, node.line, node.column}

  defp remove_unresolved(nodes, invalid) do
    for node <- nodes, not MapSet.member?(invalid, declaration_location(node)) do
      if is_list(node.children) do
        %{node | children: remove_unresolved(node.children, invalid)}
      else
        node
      end
    end
  end

  defp section_providers(candidates, extensions, name) do
    matching =
      Enum.filter(candidates, fn {extension, _kind} ->
        case extension_family(extension) do
          [] -> false
          family -> section_available?(Enum.uniq(family ++ extensions), name)
        end
      end)

    direct =
      Enum.filter(matching, fn {extension, _kind} -> section_available?([extension], name) end)

    if direct == [], do: matching, else: direct
  end

  defp activate_provider(host, node, _kind, [{extension, role}], {options, pending}) do
    role = role || extension_kind!(host, extension, node)
    {put_option!(options, role, extension, host, node), pending}
  rescue
    error in [CompileError, Parser.Error] ->
      {options, [{node, {:activation_error, error.description}, []} | pending]}
  end

  defp activate_provider(_host, node, kind, candidates, {options, pending}),
    do: {options, [{node, kind, candidates} | pending]}

  defp unresolved_extension_message(_node, _scope, {:activation_error, message}, []),
    do: message

  defp unresolved_extension_message(node, scope, kind, []),
    do: "unknown #{scope} #{kind} '#{node.name}'"

  defp unresolved_extension_message(node, scope, kind, candidates) do
    names = Enum.map_join(candidates, ", ", fn {extension, _role} -> inspect(extension) end)
    "ambiguous #{scope} #{kind} '#{node.name}'; enabled by #{names}"
  end

  defp extension_kind!(host, extension, node) do
    case extension_kinds(host, extension) do
      [] ->
        :extensions

      [kind] ->
        kind

      kinds ->
        choices = Enum.map_join(kinds, ", ", &inspect/1)

        error!(
          node,
          "#{inspect(extension)} can serve as #{choices}; select its role in use_options"
        )
    end
  end

  defp extension_kinds(host, extension) do
    behaviours =
      extension.module_info(:attributes) |> Keyword.get_values(:behaviour) |> List.flatten()

    schema = host.opt_schema()

    for kind <- host.single_extension_kinds() ++ host.many_extension_kinds(),
        behaviour = extension_behaviour(schema[kind][:type]),
        behaviour != Spark.Dsl.Extension && behaviour in behaviours,
        do: kind
  end

  defp extension_behaviour({:behaviour, behaviour}), do: behaviour

  defp extension_behaviour({wrapper, type}) when wrapper in [:wrap_list, :list],
    do: extension_behaviour(type)

  defp extension_behaviour(_), do: nil

  defp enabled_extensions(scope, host, options, inherited) do
    Enum.uniq(
      active_extensions(scope, host, options) ++ Enum.filter(inherited, &extension_module?/1)
    )
  end

  defp registered_patches(available) do
    for extension <- Enum.uniq(available),
        provider <- extension_family(extension),
        %Spark.Dsl.Patch.AddEntity{section_path: path, entity: entity} <- provider.dsl_patches(),
        reduce: %{} do
      patches ->
        Map.update(
          patches,
          {path, Atom.to_string(entity.name)},
          [{extension, entity}],
          fn matches ->
            [{extension, entity} | matches]
          end
        )
    end
  end

  defp discover_patches(state, _scope, _host, _inherited, _declarations, patches)
       when map_size(patches) == 0,
       do: state

  defp discover_patches(
         {options, _pending} = state,
         scope,
         host,
         inherited,
         declarations,
         patches
       ) do
    sections = Enum.flat_map(enabled_extensions(scope, host, options, inherited), & &1.sections())

    for {section, path, nodes} <- section_declarations(sections, declarations, []),
        node <- nodes,
        candidates = Map.get(patches, {path, node.name}),
        reduce: state do
      {options, _pending} = state ->
        extensions = enabled_extensions(scope, host, options, inherited)

        if section_member?(section, node.name) ||
             patched_entity?(extensions, section, path, node.name) do
          state
        else
          matching =
            for {extension, entity} <- candidates,
                patch_allowed?(section, entity),
                uniq: true,
                do: {extension, nil}

          case matching do
            [] -> state
            _ -> activate_provider(host, node, "declaration", matching, state)
          end
        end
    end
  end

  defp section_declarations(sections, nodes, parent_path) do
    Enum.flat_map(sections, fn section ->
      path = parent_path ++ [section.name]
      name = Atom.to_string(section.name)

      bodies =
        for %Node{name: ^name, children: children} <- nodes, is_list(children), do: children

      bodies = if section.top_level? and parent_path == [], do: [nodes | bodies], else: bodies

      Enum.flat_map(bodies, fn children ->
        [{section, path, children} | section_declarations(section.sections, children, path)]
      end)
    end)
  end

  # Spark applies the fragment's data layer when it expands use Ash.Resource.
  # Identify embedded resources before rendering so they are ordered as types.
  def embedded_resource?(options, fragments) do
    case options[:data_layer] do
      nil ->
        options[:fragments]
        |> List.wrap()
        |> Enum.any?(&(fragment_data_layer(&1, fragments) == :embedded))

      data_layer ->
        data_layer == :embedded
    end
  end

  defp inherited_data_layer(:resource, modules, fragments),
    do: Enum.find_value(modules, &fragment_data_layer(&1, fragments))

  defp inherited_data_layer(_scope, _modules, _fragments), do: nil

  defp check_fragment_data_layers(:resource, options, attachments, fragments, sources, config) do
    layers =
      for module <- fragments,
          layer = fragment_data_layer(module, config.fragments),
          do: {module, layer}

    conflict =
      case {options[:data_layer], layers} do
        {layer, [{module, fragment_layer} | _]} when not is_nil(layer) ->
          {module, "this declaration (#{inspect(layer)})", fragment_layer}

        {nil, [{first, first_layer}, {module, fragment_layer} | _]} ->
          {module, "#{inspect(first)} (#{inspect(first_layer)})", fragment_layer}

        _ ->
          nil
      end

    case conflict do
      {module, first, layer} ->
        attachment =
          Enum.find(attachments, &(module in expand_fragments([&1], :resource, config.fragments)))

        {node, _token} = Map.fetch!(sources, attachment)

        message =
          "data_layer is selected by both #{first} and #{inspect(module)} (#{inspect(layer)})"

        if config.check_declarations? do
          [
            %{
              file: node.file,
              line: node.line,
              column: node.column,
              end_column: node.end_column,
              severity: :error,
              message: message
            }
          ]
        else
          Parser.error!(node.file, {node.line, node.column, node.end_column}, message)
        end

      nil ->
        []
    end
  end

  defp check_fragment_data_layers(_scope, _options, _attachments, _fragments, _sources, _config),
    do: []

  defp with_inherited_data_layer(options, nil), do: options

  defp with_inherited_data_layer(options, layer), do: Keyword.put_new(options, :data_layer, layer)

  defp fragment_data_layer(module, fragments) do
    case Map.fetch(fragments, module) do
      {:ok, %{scope: :resource, options: options}} ->
        options[:data_layer]

      {:ok, _other_scope} ->
        nil

      :error ->
        if loaded_fragment?(module, Ash.Resource), do: module.opts()[:data_layer]
    end
  end

  def fragment_extensions(scope, options) do
    @hosts
    |> Map.fetch!(scope)
    |> configured_extensions(options)
  end

  def inherited_extensions(scope, fragments, known) do
    host = Map.fetch!(@hosts, scope)

    fragments
    |> Enum.flat_map(fn module ->
      case Map.fetch(known, module) do
        {:ok, %{scope: ^scope, extensions: extensions}} -> extensions
        {:ok, _other_scope} -> []
        :error -> loaded_fragment_extensions(module, host)
      end
    end)
    |> Enum.uniq()
  end

  defp loaded_fragment_extensions(module, host) do
    if loaded_fragment?(module, host) do
      configured_extensions(host, module.opts())
    else
      []
    end
  end

  @doc false
  def loaded_fragment?(module, host) do
    is_atom(module) && Code.ensure_loaded?(module) && function_exported?(module, :extensions, 0) &&
      function_exported?(module, :opts, 0) && module.opts()[:of] == host
  end

  defp configured_extensions(host, options) do
    host
    |> option_extensions(options, [])
    |> Enum.flat_map(fn extension ->
      cond do
        extension_module?(extension) ->
          extension_family(extension)

        # A configured emitter can name an extension that loads when its
        # generated Elixir source is compiled.
        is_atom(extension) and String.starts_with?(Atom.to_string(extension), "Elixir.") ->
          [extension]

        true ->
          []
      end
    end)
    |> Enum.uniq()
  end

  defp active_extensions(scope, host, options) do
    extensions = option_extensions(host, options, host.default_extension_kinds())
    extensions = if scope == :reactor, do: [Ash.Reactor | extensions], else: extensions

    extensions
    |> Enum.flat_map(&extension_family/1)
    |> Enum.uniq()
  end

  defp option_extensions(host, options, defaults) do
    single =
      for kind <- host.single_extension_kinds() do
        Keyword.get(options, kind, defaults[kind])
      end

    multiple =
      Enum.flat_map([:extensions | host.many_extension_kinds()], fn kind ->
        List.wrap(options[kind]) ++ List.wrap(defaults[kind])
      end)

    multiple ++ single
  end

  defp extension_family(module) do
    if extension_module?(module) do
      dependencies = module.add_extensions()
      if Enum.all?(dependencies, &extension_module?/1), do: [module | dependencies], else: []
    else
      []
    end
  end

  @doc false
  def use_option_modules(scope, option, registered) do
    with {:ok, host} <- Map.fetch(@hosts, scope),
         {_, schema} <-
           Enum.find(host.opt_schema(), fn {key, _} -> Atom.to_string(key) == option end),
         behaviour when not is_nil(behaviour) <- extension_behaviour(schema[:type]) do
      registered = available_extensions(scope, registered)

      if option == "extensions" do
        defaults = active_extensions(scope, host, [])

        for extension <- Enum.uniq(registered),
            extension not in defaults,
            extension_family(extension) != [],
            extension_kinds(host, extension) == [],
            do: extension
      else
        implicit = Enum.map(Map.get(@implicit_extensions, scope, []), &elem(&1, 0))

        (active_extensions(scope, host, []) ++ implicit ++ registered)
        |> Enum.flat_map(&extension_family/1)
        |> Enum.uniq()
        |> Enum.filter(&Spark.implements_behaviour?(&1, behaviour))
      end
    else
      _ -> []
    end
  end

  defp extension_module?(module) when is_atom(module),
    do: Code.ensure_loaded?(module) && function_exported?(module, :sections, 0)

  defp extension_module?(_), do: false

  defp section_available?(extensions, name) do
    Enum.any?(extensions, fn extension ->
      Enum.any?(extension.sections(), fn section ->
        Atom.to_string(section.name) == name or
          (section.top_level? == true &&
             (section_member?(section, name) ||
                patched_entity?(extensions, section, [section.name], name)))
      end)
    end)
  end

  defp section_member?(section, name) do
    schema_member?(section.schema, name) ||
      Enum.any?(section.sections, &(Atom.to_string(&1.name) == name)) ||
      Enum.any?(section.entities, &(Atom.to_string(&1.name) == name))
  end

  defp schema_member?(schema, name),
    do: Enum.any?(schema, fn {option, _} -> Atom.to_string(option) == name end)

  defp patched_entity?(extensions, section, path, name) do
    Enum.any?(patched_entities(extensions, section, path), &(Atom.to_string(&1.name) == name))
  end

  defp patched_entities(extensions, section, path) do
    for extension <- extensions,
        %Spark.Dsl.Patch.AddEntity{section_path: ^path, entity: entity} <- extension.dsl_patches(),
        patch_allowed?(section, entity),
        do: entity
  end

  defp patch_allowed?(section, entity) do
    section.patchable? || Enum.any?(section.entities, &(&1.target == entity.target))
  end

  @doc false
  def emit_node(node, bindings), do: emit_node(node, bindings, false, %{})

  defp emit_node(%Node{aggregate_pagination_errors: [error | _]}, _bindings, false, _behaviors),
    do: raise(error)

  defp emit_node(
         %Node{aggregate_pagination_errors: [_ | _] = errors},
         _bindings,
         true,
         _behaviors
       ),
       do: diagnostic_form(Enum.map(errors, &Ash.SparkFile.compile_error_diagnostic/1))

  defp emit_node(node, bindings, false, behaviors),
    do: emit_node!(node, bindings, false, behaviors)

  defp emit_node(node, bindings, true, behaviors) do
    emit_node!(node, bindings, true, behaviors)
  rescue
    error in [Parser.Error, CompileError] ->
      diagnostic_form([Ash.SparkFile.compile_error_diagnostic(error, node)])
  end

  defp diagnostic_form(diagnostics), do: {:__block__, [spark_diagnostics: diagnostics], []}

  defp emit_node!(
         %Node{inline_call?: true, children: nil} = node,
         bindings,
         _check?,
         _behaviors
       ),
       do: value!({:call, node.name, node.arguments}, node, bindings)

  defp emit_node!(
         %Node{name: name, arguments: arguments, children: children} = node,
         bindings,
         check?,
         behaviors
       ) do
    name = identifier!(node, name)
    node = %{node | behavior_registry: behaviors, collect_diagnostics?: check?}

    {positional, options} =
      Enum.split_while(arguments, fn value -> !match?({:option, _, _}, value) end)

    positional =
      positional
      |> Enum.with_index()
      |> Enum.map(fn {value, index} ->
        schema_value!(value, node, {:argument, index}, [index], bindings)
      end)

    options =
      options
      |> Enum.with_index(length(positional))
      |> Enum.map(fn
        {{:option, key, value}, index} ->
          position = {:option, option_key(key)}

          {option_name!(key, node), schema_value!(value, node, position, [index], bindings)}

        {entry, _index} ->
          pair!(entry, node, bindings)
      end)

    options =
      if is_list(children) do
        options ++
          [
            do: {:__block__, [], Enum.map(children, &emit_node(&1, bindings, check?, behaviors))}
          ]
      else
        options
      end

    arguments = if options == [], do: positional, else: positional ++ [options]

    constraints = if check?, do: emitted_constraints(options)

    metadata = [
      spark_range: {node.line, node.column, node.end_column},
      spark_option_locations: node.option_locations,
      spark_pagination_option_ranges: node.pagination_option_ranges,
      spark_completion_aliases: node.completion_aliases,
      spark_lexical_module: node.lexical_module,
      spark_constraint_locations: Types.constraint_locations(node),
      spark_constraint_value_ranges: if(check?, do: Types.constraint_value_ranges(node)),
      spark_constraint_values:
        if(check?, do: Types.authored_constraint_values(node, constraints)),
      spark_argument_tokens: node.argument_tokens,
      spark_interface_argument_tokens: node.interface_argument_tokens,
      spark_default_action_tokens: node.default_action_tokens,
      spark_pipeline_references: Ash.SparkFile.Pipelines.invocation_tokens(node),
      spark_expression_calls: node.expression_call_tokens,
      spark_expression_inputs: node.expression_input_tokens,
      spark_expression_argument_calls: node.expression_argument_calls,
      spark_sort_input_strings: node.sort_input_string_tokens,
      spark_expression_references: node.expression_reference_tokens,
      spark_validation_action_tokens: node.validation_action_tokens,
      spark_validation_field_ranges:
        Ash.SparkFile.ExpressionDiagnostics.validation_field_ranges(node),
      spark_concat_argument_tokens: node.concat_argument_tokens,
      spark_argument_references: node.argument_reference_tokens,
      spark_reactor_reference_tokens: node.reactor_reference_tokens,
      spark_managed_relationship: node.managed_relationship_tokens,
      spark_relationship_read_inputs: node.relationship_read_inputs,
      spark_change_target: ResourceReferences.change_target(node),
      spark_signal_mappings: node.signal_mapping_tokens,
      spark_publication_action: publication_action_token(node),
      spark_publication_tokens: node.publication_tokens
    ]

    {name, metadata, arguments}
  end

  defp emitted_constraints(options) do
    case Keyword.fetch(options, :constraints) do
      {:ok, constraints} ->
        constraints

      :error ->
        with {:__block__, _, children} <- options[:do],
             {:constraints, _, [constraints]} <- List.keyfind(children, :constraints, 0) do
          constraints
        else
          _ -> nil
        end
    end
  end

  defp publication_action_token(%Node{name: "publish"} = node) do
    tokens =
      node.arguments
      |> Enum.zip(node.argument_tokens)
      |> Enum.reject(fn {argument, _token} -> match?({:option, _, _}, argument) end)

    case tokens do
      [{_, token}, _topic] -> token
      [_event, {_, token}, _topic] -> token
      _ -> nil
    end
  end

  defp publication_action_token(_node), do: nil

  defp schema_value!(defaults, %Node{name: name} = node, position, path, bindings)
       when is_list(defaults) and
              ((name == "define" and position == {:option, "default_options"}) or
                 (name == "default_options" and position == {:argument, 0})) do
    defaults
    |> Enum.with_index()
    |> Enum.map(fn
      {{:option, key, query}, index}
      when is_list(query) and key in ["query", {:symbol, "query"}] ->
        {:query, query_build_options!(query, node, [1, index | path], bindings)}

      {{:option, key, value}, index} ->
        {option_name!(key, node), emit_typed_value!(value, node, [1, index | path], bindings, [])}

      {value, index} ->
        emit_typed_value!(value, node, [index | path], bindings, [])
    end)
  end

  defp schema_value!(value, node, position, path, bindings) do
    types = Map.get(node.schema_types, position, [])
    emit_typed_value!(value, node, path, bindings, types)
  end

  defp emit_typed_value!(value, node, path, bindings, types) do
    kind = Behaviors.slot_kind(types, node.behavior_registry)

    emit_schema_value!(value, node, path, bindings, types, kind)
  end

  defp emit_schema_value!({:list, values}, node, path, bindings, types, kind),
    do: emit_schema_value!(values, node, path, bindings, types, kind)

  defp emit_schema_value!(values, node, path, bindings, types, kind) when is_list(values) do
    item_types = Behaviors.list_binding_types(types)

    values
    |> Enum.with_index()
    |> Enum.map(fn
      {{:option, key, value}, index} ->
        key = option_name!(key, node)
        value_types = child_types(types, {:keyword_value, Atom.to_string(key)})
        {key, emit_typed_value!(value, node, [1, index | path], bindings, value_types)}

      {value, index} ->
        emit_schema_value!(value, node, [index | path], bindings, item_types, kind)
    end)
  end

  defp emit_schema_value!({:tuple, values} = value, node, path, bindings, types, kind)
       when types != [] do
    role = Parser.structured_tuple_role(values, 1)

    matching_types = Behaviors.tuple_types(types, length(values), role)
    unknown_tag = unknown_tuple_tag(role, matching_types, types)

    cond do
      unknown_tag ->
        {tag, expected} = unknown_tag
        tag_path = [{:argument, 0} | path]
        tag_node = behavior_call_node(node, tag_path)

        diagnostic_value(tag_node, fn ->
          behavior_error!(
            node,
            tag_path,
            "unknown tuple tag #{Literal.text({:symbol, tag})}, expected #{expected}"
          )
        end)

      matching_types == [] and not is_nil(kind) ->
        emit_schema_leaf!(value, node, path, bindings, types, kind)

      true ->
        types = if matching_types == [], do: types, else: matching_types

        values =
          values
          |> Enum.with_index()
          |> Enum.map(fn {value, index} ->
            types = child_types(types, Parser.structured_tuple_role(values, index))
            emit_typed_value!(value, node, [index | path], bindings, types)
          end)

        {:{}, [], values}
    end
  end

  defp emit_schema_value!({:map, entries}, node, path, bindings, types, _kind)
       when types != [] do
    key_types = child_types(types, :map_key)

    entries =
      entries
      |> Enum.with_index()
      |> Enum.map(fn {entry, index} ->
        {key, field, value} =
          case entry do
            {:option, key, value} ->
              key = option_name!(key, node)
              {key, Atom.to_string(key), value}

            {kind, key, value} when kind in [:entry, :map_entry] ->
              {emit_typed_value!(key, node, [0, index | path], bindings, key_types),
               Parser.structured_map_key(key), value}
          end

        value_types = child_types(types, {:map_value, field})
        {key, emit_typed_value!(value, node, [1, index | path], bindings, value_types)}
      end)

    {:%{}, [], entries}
  end

  defp emit_schema_value!(
         {:call, "implementation", [argument]},
         node,
         path,
         bindings,
         types,
         _kind
       ) do
    binding_node = implementation_argument_node(node, path)

    diagnostic_value(binding_node, fn ->
      validate_host_binding!(argument, binding_node, bindings, types, :value)
      Expression.binding!(argument, binding_node, bindings)
    end)
  end

  defp emit_schema_value!(value, node, path, bindings, types, kind),
    do: emit_schema_leaf!(value, node, path, bindings, types, kind)

  defp emit_schema_leaf!(value, node, path, bindings, types, kind) do
    call_node = behavior_call_node(node, path)

    diagnostic_value(call_node, fn ->
      validate_host_bindings!(value, node, path, bindings, types)

      if kind,
        do: behavior_value!(value, node, path, bindings, kind),
        else: value!(value, call_node, bindings)
    end)
  end

  defp unknown_tuple_tag({:tagged_tuple_payload, tag}, [], types) do
    case Behaviors.required_tuple_tags(types) do
      [] -> nil
      tags -> {tag, Enum.map_join(tags, " or ", &Literal.text/1)}
    end
  end

  defp unknown_tuple_tag(_role, _matching_types, _types), do: nil

  defp child_types(types, role),
    do: Enum.flat_map(types, &Behaviors.structured_binding_types(&1, [role]))

  defp diagnostic_value(%Node{collect_diagnostics?: false}, emit), do: emit.()

  defp diagnostic_value(node, emit) do
    emit.()
  rescue
    error in [Parser.Error, CompileError] ->
      diagnostic_form([Ash.SparkFile.compile_error_diagnostic(error, node)])
  end

  defp validate_host_bindings!(_value, _node, _path, _bindings, []), do: :ok

  defp validate_host_bindings!(
         {:tuple, [{:call, "implementation", [argument]}, _options]},
         node,
         path,
         bindings,
         types
       ) do
    validate_host_binding!(
      argument,
      implementation_argument_node(node, [0 | path]),
      bindings,
      types,
      :module_with_options
    )
  end

  defp validate_host_bindings!(_value, _node, _path, _bindings, _types), do: :ok

  defp validate_host_binding!(argument, node, bindings, types, form) do
    if Enum.any?(types, &Behaviors.host_binding_type?/1) do
      {name, binding} =
        Expression.resolve_binding!(argument, node, bindings)

      value = if form == :module_with_options, do: {binding, []}, else: binding

      if !Enum.any?(types, &Behaviors.binding_compatible?(value, &1)) do
        expectation =
          case Behaviors.kind_for_types(types) do
            nil -> Behaviors.callback_expectation(types)
            kind -> "the expected #{Behaviors.label(kind)} type"
          end

        Parser.error!(
          node.file,
          {node.line, node.column, node.end_column},
          "implementation '#{name}' does not match #{expectation}"
        )
      end
    end
  end

  @doc false
  def emit_behavior_reference!(value, node, locations, bindings, kind) do
    node = %{node | behavior_call_tokens: locations}
    emit_schema_value!(value, node, [0], bindings, [], kind)
  end

  defp behavior_value!(
         {:call, "implementation", _} = value,
         node,
         _path,
         bindings,
         _kind
       ),
       do: value!(value, node, bindings)

  defp behavior_value!(
         {:call, name, _arguments} = value,
         node,
         path,
         bindings,
         {:alternatives, kinds}
       ) do
    case Behaviors.matching_kinds(kinds, node.behavior_registry, name) do
      [kind] ->
        behavior_value!(value, node, path, bindings, kind)

      [] ->
        labels = Enum.map_join(kinds, " or ", &Behaviors.label/1)
        behavior_error!(node, path, "unknown #{labels} helper '#{name}'")

      matches ->
        labels = matches |> Enum.map(&Behaviors.label/1) |> Enum.uniq() |> Enum.join(" and ")

        behavior_error!(
          node,
          path,
          "ambiguous helper '#{name}' for #{labels}. Use a qualified helper or implementation(name)."
        )
    end
  end

  defp behavior_value!({:call, name, arguments} = value, node, path, bindings, kind) do
    cond do
      registration = Behaviors.resolve(node.behavior_registry, kind, name) ->
        {positional, named} =
          Enum.split_while(arguments, fn argument -> !match?({:option, _, _}, argument) end)

        marker = make_ref()

        positional =
          positional
          |> Enum.with_index()
          |> Enum.map(fn {argument, index} ->
            {_key, definition} = Enum.at(registration.arguments, index, {nil, []})
            registered_argument!(argument, definition, node, [index | path], bindings, marker)
          end)

        named =
          named
          |> Enum.with_index(length(positional))
          |> Enum.map(fn
            {{:option, key, argument}, index} ->
              key = option_name!(key, node)
              definition = Keyword.get(registration.arguments, key, [])

              {key,
               registered_argument!(
                 argument,
                 definition,
                 node,
                 [1, index | path],
                 bindings,
                 marker
               )}

            _ ->
              behavior_error!(node, path, "write positional arguments before keyword arguments")
          end)

        emit_registered_behavior!(registration, positional, named, marker, node, path, kind, name)

      length(arguments) == 1 && Behaviors.validation_combiner?(kind, name) ->
        [condition] = arguments
        types = [{:wrap_list, Ash.Resource.Validation.validation_type()}]
        argument = emit_schema_value!(condition, node, [0 | path], bindings, types, kind)
        native_behavior_call!(kind, name, [argument], behavior_call_node(node, path))

      Behaviors.builtin?(kind, name) || Behaviors.qualified_builtin_namespace?(kind, name) ->
        behavior_builtin!(kind, value, behavior_call_node(node, path), path, bindings)

      true ->
        behavior_error!(node, path, "unknown #{Behaviors.label(kind)} '#{name}'")
    end
  end

  defp behavior_value!(name, node, path, bindings, {:alternatives, kinds})
       when is_binary(name) do
    if Behaviors.matching_kinds(kinds, node.behavior_registry, name) != [] do
      behavior_error!(node, path, "write the '#{name}' helper call with parentheses")
    end

    value!(name, node, bindings)
  end

  defp behavior_value!(name, node, path, bindings, kind) when is_binary(name) do
    if Behaviors.builtin?(kind, name) || Behaviors.resolve(node.behavior_registry, kind, name) do
      behavior_error!(node, path, "write the '#{name}' helper call with parentheses")
    end

    value!(name, node, bindings)
  end

  defp behavior_value!(value, node, _path, bindings, _kind), do: value!(value, node, bindings)

  defp behavior_builtin!({:extension, _, _} = kind, {:call, name, args}, node, _path, bindings) do
    arguments = declaration_arguments!(name, args, node, bindings)
    native_behavior_call!(kind, name, arguments, node)
  end

  defp behavior_builtin!(kind, {:call, "expr", _} = value, node, _path, bindings)
       when kind in [:policy_check, :calculation],
       do: value!(value, node, bindings)

  defp behavior_builtin!(:policy_check, {:call, name, [_] = args}, node, _path, bindings)
       when name in [
              "action_type",
              "Ash.Policy.Check.Builtins.action_type",
              "Elixir.Ash.Policy.Check.Builtins.action_type"
            ] do
    [argument] = declaration_arguments!(name, args, node, bindings)

    case policy_action_type_errors(argument, node) do
      [] ->
        native_behavior_call!(:policy_check, name, [argument], node)

      errors when node.collect_diagnostics? ->
        diagnostic_form(Enum.map(errors, &Ash.SparkFile.compile_error_diagnostic/1))

      [error | _] ->
        raise error
    end
  end

  defp behavior_builtin!(kind, {:call, name, args}, node, path, bindings) do
    validate_builtin_bindings!(kind, name, args, node, path, bindings)
    callback = builtin_callback(kind, name)
    schema = Behaviors.builtin_options(kind, name, :diagnostics)

    arguments = builtin_arguments!(kind, name, args, node, path, bindings)

    if callback do
      {index, arity} = callback
      validate_hook_arity!("#{node.name} #{name}", Enum.at(arguments, index), arity, node)
    end

    errors =
      builtin_positional_errors(kind, name, arguments, node, path) ++
        builtin_option_errors(name, schema, arguments, node, path)

    case errors do
      [] ->
        native_behavior_call!(kind, name, arguments, node)

      errors when node.collect_diagnostics? ->
        diagnostic_form(Enum.map(errors, &Ash.SparkFile.compile_error_diagnostic/1))

      [error | _] ->
        raise error
    end
  end

  defp native_behavior_call!(kind, name, arguments, node) do
    module = Behaviors.builtins_module(kind)

    function =
      name
      |> String.replace_prefix("Elixir.", "")
      |> String.replace_prefix(inspect(module) <> ".", "")

    builtin_module_call!(module, function, name, arguments, node)
  end

  defp validate_builtin_bindings!(kind, name, arguments, node, path, bindings) do
    arguments
    |> Enum.with_index()
    |> Enum.each(fn
      {{:call, "implementation", [argument]}, index} ->
        if type = Behaviors.builtin_binding_type(kind, name, index) do
          call_node = behavior_call_node(node, [index | path])
          {binding_name, value} = Expression.resolve_binding!(argument, call_node, bindings)

          case Spark.Options.validate_single_value(type, :implementation, value) do
            {:ok, _} ->
              :ok

            {:error, error} ->
              location =
                Map.get(node.behavior_call_tokens, [{:argument, index} | path]) ||
                  {call_node.line, call_node.column, call_node.end_column}

              Parser.error!(
                node.file,
                location,
                "invalid implementation '#{binding_name}' for #{name}: #{Exception.message(error)}"
              )
          end
        end

      _ ->
        :ok
    end)
  end

  defp builtin_arguments!(:preparation, name, [{:list, options}], node, path, bindings)
       when name in @query_build_names do
    [query_build_options!(options, node, [0 | path], bindings)]
  end

  defp builtin_arguments!(
         :preparation,
         name,
         [{:option, _, _} | _] = options,
         node,
         path,
         bindings
       )
       when name in @query_build_names do
    [query_build_options!(options, node, path, bindings)]
  end

  defp builtin_arguments!(_kind, name, arguments, node, _path, bindings),
    do: declaration_arguments!(name, arguments, node, bindings)

  defp query_build_options!({:list, options}, node, path, bindings),
    do: query_build_options!(options, node, path, bindings)

  defp query_build_options!(options, node, path, bindings) do
    options
    |> Enum.with_index()
    |> Enum.map(fn
      {{:option, key, value}, index} ->
        key = option_name!(key, node)
        {key, query_build_option!(key, value, node, [1, index | path], bindings)}

      {value, _index} ->
        call_arg!(value, node, bindings)
    end)
  end

  defp query_build_option!(
         :calculate,
         {:tuple, [name, type, implementation | arguments]},
         node,
         path,
         bindings
       )
       when length(arguments) <= 1 do
    implementation =
      emit_schema_value!(
        implementation,
        node,
        [2 | path],
        bindings,
        [{:spark_behaviour, Ash.Resource.Calculation}],
        :calculation
      )

    {:{}, [],
     [
       call_arg!(name, node, bindings),
       call_arg!(type, node, bindings),
       implementation
       | Enum.map(arguments, &call_arg!(&1, node, bindings))
     ]}
  end

  defp query_build_option!(
         :aggregate,
         {:tuple, [name, {:symbol, "custom"} = kind, target, options]},
         node,
         path,
         bindings
       )
       when is_list(options) do
    query_build_option!(
      :aggregate,
      {:tuple, [name, kind, target, {:list, options}]},
      node,
      path,
      bindings
    )
  end

  defp query_build_option!(
         :aggregate,
         {:tuple, [name, {:symbol, "custom"}, target, {:list, options}]},
         node,
         path,
         bindings
       ) do
    options =
      options
      |> Enum.with_index()
      |> Enum.map(fn
        {{:option, key, value}, index} ->
          case option_name!(key, node) do
            :implementation ->
              {:implementation,
               emit_schema_value!(
                 value,
                 node,
                 [1, index, 3 | path],
                 bindings,
                 [{:spark_behaviour, Ash.Resource.Aggregate.CustomAggregate}],
                 :custom_aggregate
               )}

            key ->
              {key, call_arg!(value, node, bindings)}
          end

        {value, _index} ->
          call_arg!(value, node, bindings)
      end)

    {:{}, [],
     [call_arg!(name, node, bindings), :custom, call_arg!(target, node, bindings), options]}
  end

  defp query_build_option!(_key, value, node, _path, bindings),
    do: call_arg!(value, node, bindings)

  defp builtin_positional_errors(:calculation, name, [keys | rest], node, path)
       when length(rest) <= 1 and
              name in [
                "concat",
                "Ash.Resource.Calculation.Builtins.concat",
                "Elixir.Ash.Resource.Calculation.Builtins.concat"
              ] do
    if Macro.quoted_literal?(keys) do
      {keys, _bindings} = Code.eval_quoted(keys)

      case Ash.Resource.Calculation.Concat.init(keys: keys) do
        {:ok, _} ->
          []

        {:error, _} when is_list(keys) ->
          for {key, index} <- Enum.with_index(keys), not is_atom(key) do
            builtin_argument_error(
              node,
              [{:argument, index}, 0 | path],
              [{:argument, 0} | path],
              "Expected a field name in concat, got: #{inspect(key)}."
            )
          end

        {:error, _} ->
          [
            builtin_argument_error(
              node,
              [{:argument, 0} | path],
              path,
              "Expected a list of field names in concat, got: #{inspect(keys)}."
            )
          ]
      end
    else
      []
    end
  end

  defp builtin_positional_errors(_kind, _name, _arguments, _node, _path), do: []

  defp builtin_argument_error(node, position, fallback, message) do
    location =
      Map.get(node.behavior_call_tokens, position) || Map.get(node.behavior_call_tokens, fallback)

    {line, column, end_column} =
      case location do
        {_, _, _} = range -> range
        {token, {line, column}} -> {line, column, column + Parser.utf16_length(token)}
        nil -> {node.line, node.column, node.end_column}
      end

    Parser.Error.exception(
      file: node.file,
      line: line,
      column: column,
      end_column: end_column,
      description: message
    )
  end

  defp builtin_option_errors(_name, nil, _arguments, _node, _path), do: []

  defp builtin_option_errors(name, {positional, schema}, arguments, node, path) do
    {options, rest} = List.pop_at(arguments, -1)

    if is_list(options) && Keyword.keyword?(options) && positional == length(rest) do
      name = List.last(String.split(name, "."))

      for {key, value} <- options,
          {location, message} <- List.wrap(builtin_option_error(schema, key, value)) do
        key = Atom.to_string(key)

        builtin_argument_error(
          node,
          [{:option, key, location} | path],
          path,
          "#{name}: #{message}"
        )
      end
    else
      []
    end
  end

  defp builtin_option_error(schema, key, value) do
    case Keyword.fetch(schema, key) do
      :error ->
        {:key, "unknown option #{inspect(key)}"}

      {:ok, definition} ->
        if Macro.quoted_literal?(value) do
          {literal, _} = Code.eval_quoted(value)

          case Spark.Options.validate([{key, literal}], [{key, definition}]) do
            {:ok, _} -> nil
            {:error, error} -> {:value, Exception.message(error)}
          end
        end
    end
  end

  defp policy_action_type_errors(argument, node) do
    if Macro.quoted_literal?(argument) do
      {value, _bindings} = Code.eval_quoted(argument)
      types = Ash.Resource.Actions.types()
      tokens = Map.get(node.policy_action_type_tokens, {node.line, node.column}, [])

      for {type, index} <- Enum.with_index(List.wrap(value)), type not in types do
        {line, column, end_column} =
          case Enum.at(tokens, index) do
            {token, {line, column}} -> {line, column, column + Parser.utf16_length(token)}
            nil -> {node.line, node.column, node.end_column}
          end

        Parser.Error.exception(
          file: node.file,
          line: line,
          column: column,
          end_column: end_column,
          description: "Invalid action type: #{inspect(type)}"
        )
      end
    else
      []
    end
  end

  defp emit_registered_behavior!(registration, positional, named, marker, node, path, kind, name) do
    label = "#{Behaviors.label(kind)} '#{name}'"

    with {:ok, options} <- Behaviors.arguments(registration, positional, named) do
      position = behavior_argument_positions(node, path, options, length(positional))
      implementation = registration.implementation
      schema = registration.schema
      file = node.file

      case behavior_argument_ast(options, marker) do
        {ast, true} ->
          # Preserve argument diagnostics for static siblings of expressions. If the
          # generated code fails inside a surrounding DSL macro, it can mask the error.
          deferred =
            for {key, value} <- options,
                Keyword.has_key?(schema.schema, key),
                {_ast, true} <- [behavior_argument_ast(value, marker)],
                do: key

          static_schema = %{schema | schema: Keyword.drop(schema.schema, deferred)}

          Behaviors.bind!(
            implementation,
            static_schema,
            Keyword.drop(options, deferred),
            file,
            position,
            label
          )

          quote do
            require Ash.Expr, warn: false

            Ash.SparkFile.Behaviors.bind!(
              unquote(implementation),
              unquote(Macro.escape(schema)),
              unquote(ast),
              unquote(file),
              unquote(Macro.escape(position)),
              unquote(label)
            )
          end

        {_ast, false} ->
          implementation
          |> Behaviors.bind!(schema, options, file, position, label)
          |> Macro.escape()
      end
    else
      {:error, message} -> behavior_error!(node, path, "invalid #{label}: #{message}")
    end
  rescue
    ArgumentError ->
      label = "#{Behaviors.label(kind)} '#{name}'"

      behavior_error!(
        node,
        path,
        "cannot emit options for #{label}. Use implementation(name) with a remote function capture for callback options"
      )
  end

  defp behavior_argument_positions(node, path, options, positional_count) do
    %{line: line, column: column, end_column: end_column} = behavior_call_node(node, path)

    arguments =
      options
      |> Keyword.keys()
      |> Enum.with_index()
      |> Enum.flat_map(fn
        {key, index} when index < positional_count ->
          [{{:value, key}, [{:argument, index} | path]}]

        {key, _index} ->
          name = Atom.to_string(key)

          [
            {{:key, key}, [{:option, name, :key} | path]},
            {{:value, key}, [{:argument_value, name} | path]}
          ]
      end)
      |> Map.new(fn {slot, token_path} ->
        {slot, Map.get(node.behavior_call_tokens, token_path)}
      end)
      |> Map.reject(fn {_slot, token} -> is_nil(token) end)

    %{call: {line, column, end_column}, arguments: arguments}
  end

  defp behavior_argument_ast({marker, expression}, marker), do: {expression, true}

  defp behavior_argument_ast(values, marker) when is_list(values) do
    Enum.map_reduce(values, false, fn value, deferred? ->
      {ast, expression?} = behavior_argument_ast(value, marker)
      {ast, deferred? or expression?}
    end)
  end

  defp behavior_argument_ast(tuple, marker) when is_tuple(tuple) do
    {items, deferred?} = behavior_argument_ast(Tuple.to_list(tuple), marker)
    {{:{}, [], items}, deferred?}
  end

  defp behavior_argument_ast(map, marker) when is_map(map) do
    {entries, deferred?} = behavior_argument_ast(Map.to_list(map), marker)

    ast =
      {:%{}, [], Enum.map(entries, fn {:{}, _, [key, value]} -> {key, value} end)}

    {ast, deferred?}
  end

  defp behavior_argument_ast(value, _marker), do: {Macro.escape(value), false}

  defp registered_argument!(value, definition, node, path, bindings, marker) do
    type = Behaviors.definition_type(definition)

    if Behaviors.behavior_type?(type) do
      quoted = emit_typed_value!(value, node, path, bindings, [type])

      if Macro.quoted_literal?(quoted) do
        {literal, _} = Code.eval_quoted(quoted)
        literal
      else
        {marker, quoted}
      end
    else
      static_behavior_argument!(value, node, path, bindings, marker)
    end
  end

  defp static_behavior_argument!({:call, "expr", [expression]}, node, path, bindings, marker) do
    expression = Expression.emit(expression, behavior_call_node(node, path), bindings)
    {marker, {{:., [], [Ash.Expr, :expr]}, [], [expression]}}
  end

  defp static_behavior_argument!(
         {:call, "implementation", [argument]},
         node,
         path,
         bindings,
         _marker
       ) do
    {_name, implementation} =
      Expression.resolve_binding!(argument, behavior_call_node(node, path), bindings)

    implementation
  end

  defp static_behavior_argument!({:list, values}, node, path, bindings, marker),
    do: static_behavior_argument!(values, node, path, bindings, marker)

  defp static_behavior_argument!(values, node, path, bindings, marker) when is_list(values),
    do: Enum.map(values, &static_behavior_argument!(&1, node, path, bindings, marker))

  defp static_behavior_argument!({:tuple, values}, node, path, bindings, marker),
    do: values |> static_behavior_argument!(node, path, bindings, marker) |> List.to_tuple()

  defp static_behavior_argument!({:map, entries}, node, path, bindings, marker),
    do: Map.new(entries, &static_behavior_argument!(&1, node, path, bindings, marker))

  defp static_behavior_argument!({kind, key, value}, node, path, bindings, marker)
       when kind in [:entry, :map_entry],
       do:
         {static_behavior_argument!(key, node, path, bindings, marker),
          static_behavior_argument!(value, node, path, bindings, marker)}

  defp static_behavior_argument!({:option, key, value}, node, path, bindings, marker),
    do: {option_name!(key, node), static_behavior_argument!(value, node, path, bindings, marker)}

  defp static_behavior_argument!(value, node, path, bindings, _marker) do
    quoted = call_arg!(value, node, bindings)

    if Macro.quoted_literal?(quoted) do
      {literal, _} = Code.eval_quoted(quoted)
      literal
    else
      behavior_error!(node, path, "expected a static argument for the registered behavior")
    end
  end

  defp behavior_call_node(node, path) do
    case Map.get(node.behavior_call_tokens, path) do
      {line, column, end_column} ->
        %{node | line: line, column: column, end_column: end_column}

      {token, {line, column}} ->
        %{node | line: line, column: column, end_column: column + Parser.utf16_length(token)}

      nil ->
        node
    end
  end

  defp implementation_argument_node(node, path) do
    node
    |> behavior_call_node(path)
    |> behavior_call_node([{:argument, 0} | path])
  end

  defp behavior_error!(node, path, message) do
    location =
      Map.get(node.behavior_call_tokens, path) ||
        Enum.at(node.argument_tokens, List.last(path)) ||
        {node.line, node.column, node.end_column}

    Parser.error!(node.file, location, message)
  end

  defp value!({:bitstring, _} = bitstring, _node, _bindings),
    do: Literal.emit_bitstring(bitstring)

  defp value!({:regex_sigil, _, _, _} = sigil, _node, _bindings),
    do: Literal.emit_regex_sigil(sigil)

  defp value!({:integer_range, parts}, node, _bindings),
    do: Literal.emit_integer_range!(parts, node)

  defp value!({:constant_expression, value}, node, bindings), do: value!(value, node, bindings)

  defp value!({:literal, value}, _node, _bindings), do: Macro.escape(value)
  defp value!({:string, value}, _node, _bindings), do: value
  defp value!({:symbol, name}, _node, _bindings), do: String.to_atom(name)

  defp value!({:tuple, [left, right]}, node, bindings),
    do: {value!(left, node, bindings), value!(right, node, bindings)}

  defp value!({:tuple, values}, node, bindings),
    do: {:{}, [], Enum.map(values, &value!(&1, node, bindings))}

  defp value!({:map, entries}, node, bindings),
    do: {:%{}, [], Enum.map(entries, &map_entry!(&1, node, bindings))}

  defp value!({:struct, name, fields}, node, bindings),
    do: Literal.struct!(name, value!(fields, node, bindings), node)

  defp value!({:option, _, _} = entry, node, bindings), do: pair!(entry, node, bindings)

  defp value!({:call, "expr", [expression]}, node, bindings) do
    emit_ash_expr_macro(:expr, [Expression.emit(expression, node, bindings)], node)
  end

  defp value!({:call, name, [left, right]}, node, bindings) when name in ["where", "or_where"] do
    operands = Enum.map([left, right], &Expression.emit(&1, node, bindings))
    emit_ash_expr_macro(identifier!(node, name), operands, node)
  end

  defp value!({:call, "calc", [_ | _] = arguments}, node, bindings) do
    emit_ash_expr_macro(:calc, declaration_arguments!("calc", arguments, node, bindings), node)
  end

  defp value!({:call, name, arguments}, node, bindings) when Literal.is_constructor(name),
    do: Expression.emit_literal!(name, arguments, node, bindings)

  defp value!({:call, "struct", [{:reference, name}, {:map, _} = fields]}, node, bindings),
    do: Literal.struct!(Enum.join(name, "."), call_arg!(fields, node, bindings), node)

  defp value!({:call, "struct", _}, node, _bindings),
    do: error!(node, "expected struct(ModuleName, %{fields})")

  defp value!({:call, "implementation", [argument]}, node, bindings),
    do: Expression.binding!(argument, node, bindings)

  defp value!({:call, "implementation", _}, node, _bindings),
    do: error!(node, "expected implementation(name) with one binding name")

  defp value!({:call, "Ash.Sort.expr_sort", [expression | type]}, node, bindings)
       when length(type) <= 1 do
    arguments = [
      Expression.emit(expression, node, bindings) | Enum.map(type, &call_arg!(&1, node, bindings))
    ]

    quote do
      require Ash.Sort
      Ash.Sort.expr_sort(unquote_splicing(arguments))
    end
  end

  defp value!({:call, "Ash.Sort.expr_sort", _}, node, _bindings),
    do: error!(node, "expected Ash.Sort.expr_sort(expression, optional_type)")

  defp value!({:call, "Ash.Query." <> _, _}, node, _bindings),
    do: error!(node, Expression.query_call_message())

  defp value!({:call, name, args}, node, bindings) do
    declaration_call!(name, declaration_arguments!(name, args, node, bindings), node)
  end

  defp value!({:list, values}, node, bindings), do: value!(values, node, bindings)

  defp value!(values, node, bindings) when is_list(values),
    do: Enum.map(values, &value!(&1, node, bindings))

  defp value!(<<initial, _::binary>> = number, node, _bindings)
       when initial == ?- or initial in ?0..?9 do
    case Parser.number(number) do
      {:ok, value} -> value
      :error -> error!(node, "invalid numeric literal #{inspect(number)}")
    end
  end

  defp value!(<<letter, _::binary>> = module, node, _bindings) when letter in ?A..?Z,
    do: builtin_call(module, [], node) || module!(node, module)

  defp value!("__MODULE__", _node, _bindings), do: {:__MODULE__, [], nil}
  defp value!(name, node, _bindings), do: identifier!(node, name)

  defp emit_ash_expr_macro(name, arguments, %Node{name: declaration})
       when declaration in ["define", "default_options"] do
    quote do
      require Ash.Expr, warn: false
      Ash.Expr.unquote(name)(unquote_splicing(arguments))
    end
  end

  defp emit_ash_expr_macro(name, arguments, _node), do: call(name, arguments)

  defp declaration_arguments!(name, args, node, bindings) do
    {positional, options} =
      Enum.split_while(args, fn value -> !match?({:option, _, _}, value) end)

    positional =
      case {name, positional} do
        {"calc", [expression | args]} ->
          [
            Expression.emit(expression, node, bindings)
            | Enum.map(args, &call_arg!(&1, node, bindings))
          ]

        _ ->
          Enum.map(positional, &call_arg!(&1, node, bindings))
      end

    options =
      Enum.map(options, fn
        {:option, key, value} -> {option_name!(key, node), call_arg!(value, node, bindings)}
        _ -> error!(node, "expected an option after a named argument")
      end)

    if options == [], do: positional, else: positional ++ [options]
  end

  defp declaration_call!(name, arguments, node) do
    case builtin_call(name, arguments, node) do
      nil ->
        if MapSet.member?(@host_call_names, name) || String.contains?(name, ".") do
          host_call_error!(node, name)
        end

        call(identifier!(node, name), arguments)

      builtin ->
        builtin
    end
  end

  defp host_call_error!(node, name) do
    Parser.error!(
      node.file,
      {node.line, node.column, node.end_column},
      "move '#{name}' to a named host implementation and refer to it with implementation(name)"
    )
  end

  defp builtin_call("Elixir.Ash." <> name, arguments, node),
    do: builtin_call("Ash." <> name, arguments, node)

  defp builtin_call("Ash." <> _ = name, arguments, node) do
    {function, parts} = name |> String.split(".") |> List.pop_at(-1)

    if module = Map.get(@builtin_modules, Enum.join(parts, ".")),
      do: builtin_module_call!(module, function, name, arguments, node)
  end

  defp builtin_call(_name, _arguments, _node), do: nil

  defp builtin_module_call!(module, function, name, arguments, node) do
    exports =
      for kind <- [:functions, :macros],
          {export, arity} <- module.__info__(kind),
          Atom.to_string(export) == function,
          do: {export, arity, kind}

    arity = length(arguments)

    case Enum.find(exports, &(elem(&1, 1) == arity)) do
      {export, ^arity, :functions} ->
        {{:., [], [module, export]}, [], arguments}

      {export, ^arity, :macros} ->
        remote_call = {{:., [], [module, export]}, [], arguments}
        {:__block__, [], [{:require, [], [module]}, remote_call]}

      nil when exports == [] ->
        namespace = if Map.has_key?(@builtin_modules, inspect(module)), do: "Ash DSL", else: "DSL"
        error!(node, "unknown #{namespace} built-in #{name}")

      nil ->
        expected = exports |> Enum.map(&elem(&1, 1)) |> Enum.sort() |> Enum.join(" or ")
        error!(node, "#{name} expected #{expected} arguments, got #{arity}")
    end
  end

  defp validate_hook_arity!(name, callback, arity, node) do
    if not match?({:&, _, [{:/, _, [_, ^arity]}]}, callback),
      do:
        Parser.error!(
          node.file,
          {node.line, node.column, node.end_column},
          "#{name} expects a remote function of arity #{arity}"
        )
  end

  @doc false
  def emit_static_value(value, node, bindings \\ %{}), do: call_arg!(value, node, bindings)

  defp call_arg!({:native_template, literal, _parts}, node, bindings),
    do: value!(literal, node, bindings)

  defp call_arg!({:template, _parts}, node, _bindings),
    do: error!(node, "string templates require an Ash expression such as expr(...)")

  defp call_arg!({:reference, parts}, node, bindings),
    do: value!(Enum.join(parts, "."), node, bindings)

  defp call_arg!({:list, values}, node, bindings),
    do: Enum.map(values, &call_arg!(&1, node, bindings))

  defp call_arg!({:tuple, [left, right]}, node, bindings),
    do: {call_arg!(left, node, bindings), call_arg!(right, node, bindings)}

  defp call_arg!({:tuple, values}, node, bindings),
    do: {:{}, [], Enum.map(values, &call_arg!(&1, node, bindings))}

  defp call_arg!({:map, entries}, node, bindings),
    do: {:%{}, [], Enum.map(entries, &call_arg!(&1, node, bindings))}

  defp call_arg!({kind, key, value}, node, bindings) when kind in [:entry, :map_entry],
    do: {call_arg!(key, node, bindings), call_arg!(value, node, bindings)}

  defp call_arg!({:option, name, value}, node, bindings),
    do: {option_name!(name, node), call_arg!(value, node, bindings)}

  defp call_arg!(value, node, bindings), do: value!(value, node, bindings)

  defp map_entry!({:map_entry, key, value}, node, bindings),
    do: {value!(key, node, bindings), value!(value, node, bindings)}

  defp map_entry!(entry, node, bindings), do: pair!(entry, node, bindings)

  defp pair!({:option, key, value}, node, bindings),
    do: {option_name!(key, node), value!(value, node, bindings)}

  defp pair!(_entry, node, _bindings), do: error!(node, "expected a named option")

  defp option_name!({kind, name}, _node) when kind in [:symbol, :string],
    do: String.to_atom(name)

  defp option_name!(name, node), do: identifier!(node, name)

  defp identifier!(node, name) do
    if Ash.SparkFile.Identifier.name?(name) do
      String.to_atom(name)
    else
      error!(node, "expected a DSL name, got #{inspect(name)}")
    end
  end
end
