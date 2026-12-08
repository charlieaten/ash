# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Completion do
  @moduledoc false

  alias Ash.SparkFile.{
    Aliases,
    Behaviors,
    Declarations,
    Expression,
    Identifier,
    Literal,
    Parser,
    Signals,
    Types
  }

  alias Ash.SparkFile.Completion.Fields

  @scopes %{
    "resource" => :resource,
    "domain" => :domain,
    "typed_struct" => :typed_struct,
    "signals" => :signals,
    "reactor" => :reactor,
    "enum" => :enum,
    "new_type" => :new_type
  }

  @type_kind 22
  @relative_module_prefix "__MODULE__."
  @relative_module_suffix ~r/(?<!#{Ash.SparkFile.Identifier.continue_pattern()}|[.!?:])__MODULE__\.\z/u

  def items(
        prefix,
        extensions \\ [],
        bindings \\ %{},
        sources \\ fn -> [] end,
        document \\ nil,
        compiled_names \\ fn -> %{} end,
        behavior_registrations \\ [],
        function_hover \\ nil
      ) do
    {document, cursor_end, cursor} =
      case document do
        {contents, end_offset, position} -> {contents, end_offset, position}
        {contents, end_offset} -> {contents, end_offset, nil}
        contents -> {contents, nil, nil}
      end

    sort_edit = sort_input_edit(document, prefix, cursor)
    relative? = is_nil(sort_edit) and Regex.match?(@relative_module_suffix, prefix)

    prefix =
      if relative?, do: String.replace_suffix(prefix, @relative_module_prefix, ""), else: prefix

    registry = behavior_registry(behavior_registrations)

    select_behavior =
      fn path, position, value, fallback ->
        schema_behavior_context(
          path,
          position,
          value,
          fallback,
          extensions,
          bindings,
          sources,
          document,
          registry
        )
      end

    {context, sort_edit} =
      case sort_edit do
        %{prefix: quoted_prefix} ->
          context = Parser.quoted_completion_context(quoted_prefix, select_behavior)

          if quoted_sort_context?(context),
            do: {context, sort_edit},
            else: {Parser.completion_context(prefix, select_behavior), nil}

        nil ->
          {Parser.completion_context(prefix, select_behavior), nil}
      end

    {constant_scope, constant_contexts} =
      constant_typed_contexts(context, prefix, document, cursor_end)

    context = complete_typed_context(context, prefix, document, cursor_end)

    {context, registry} =
      case context do
        {:scoped_behavior, context, registry} -> {context, registry}
        context -> {context, registry}
      end

    {context, keyword_container} =
      case context do
        {{:keyword_argument, count, candidate, fallback}, [root | path]} ->
          path = dsl_path(path)

          if positional_list?(candidate, fallback, path) do
            {fallback, nil}
          else
            container =
              declaration_container(
                scope(root),
                root,
                path,
                extensions,
                bindings,
                sources,
                document
              )

            if keyword_option_containers(container, path, count) == [] or
                 schema_list_available?(container, path, fallback),
               do: {fallback, nil},
               else: {candidate, container}
          end

        context ->
          {context, nil}
      end

    completion =
      if constant_contexts == [], do: context, else: {:constant_typed_values, constant_contexts}

    scope = if constant_contexts == [], do: context, else: constant_scope

    case completion do
      {:constant_typed_values, contexts} ->
        constant_typed_items(
          contexts,
          prefix,
          extensions,
          bindings,
          sources,
          document,
          compiled_names,
          registry
        )

      {:tuple_tags, tags} ->
        tags |> Enum.map(&{:literal, &1}) |> value_items()

      {:behavior_names, kind} ->
        behavior_name_items(registry, kind)

      {:behavior_argument, kind, name, position} ->
        registered_behavior_argument_items(registry, kind, name, position)

      {:behavior_list_argument, kind, name, position, list} ->
        registered_behavior_list_items(registry, kind, name, position, list)

      {:behavior_argument_values, kind, name, position, values} ->
        items = registered_behavior_argument_items(registry, kind, name, position)
        Enum.uniq_by(items ++ value_items(Enum.map(values, &{:literal, &1})), & &1.label)

      {:builtin_options, schema, {:keys, used}} ->
        builtin_option_items(schema, used)

      {:builtin_options, schema, {:value, name}} ->
        for {key, definition} <- schema,
            Atom.to_string(key) == name,
            item <- value_items([definition[:type]]),
            do: item

      {:builtin_options, schema, {:list, name, list}} ->
        nested_list_items(schema, name, list)

      {:behavior_binding, kind, name, position, spelling, path} ->
        registered_behavior_binding_items(
          registry,
          kind,
          name,
          position,
          bindings,
          spelling,
          path
        )

      {{:constant, names}, []} ->
        names |> Enum.sort() |> Enum.map(&item("@" <> &1, 21, &1))

      {:binding, spelling} ->
        binding_items(bindings, spelling)

      {:typed_binding, types, spelling, form} ->
        schema_binding_items(bindings, types, spelling, form)

      {{:schema_binding, option, spelling, form}, [root | path]} ->
        path = dsl_path(path)

        container =
          declaration_container(
            scope(root),
            root,
            path,
            extensions,
            bindings,
            sources,
            document
          )

        schema_binding_items(
          bindings,
          for(
            definition <- option_definitions(containers(container, path), option),
            do: definition[:type]
          ),
          spelling,
          form
        )

      {:expression_binding, kind, spelling} ->
        bindings
        |> Enum.filter(fn {_name, value} ->
          Expression.expression_binding?(kind, value) and emittable_binding?(value)
        end)
        |> Map.new()
        |> binding_items(spelling)

      {:binding, spelling, arity} ->
        bindings
        |> Enum.filter(fn {_name, value} ->
          is_function(value, arity) and Function.info(value, :type) == {:type, :external}
        end)
        |> Map.new()
        |> binding_items(spelling)

      {:body, []} ->
        Enum.map(Map.keys(@scopes) ++ ~w(spark fragment), &item(&1, 9, &1 <> " "))

      {{:expression, segments}, [root | path]} ->
        path = Parser.atomic_insert_path(path, document)

        sources =
          scoped_action_completion_sources(root, dsl_path(path), document, prefix, sources)

        case List.last(segments) do
          {:behavior_names, kind} ->
            behavior_name_items(registry, kind)

          {:behavior_argument, kind, name, position} ->
            registered_behavior_argument_items(registry, kind, name, position)

          {:behavior_list_argument, kind, name, position, list} ->
            registered_behavior_list_items(registry, kind, name, position, list)

          {:behavior_binding, kind, name, position, spelling, path} ->
            registered_behavior_binding_items(
              registry,
              kind,
              name,
              position,
              bindings,
              spelling,
              path
            )

          {:behavior_field_or_option, fields, schema, used} ->
            Fields.items(root, path, [fields], sources, extensions, bindings, compiled_names) ++
              builtin_option_items(schema, used)

          :cast_type ->
            type_items(:symbol)
            |> expand_project_names(prefix, root, sources, compiled_names)
            |> Enum.uniq_by(& &1.label)
            |> Enum.sort_by(& &1.label)

          {:expression_argument, ^function_hover, relationships, _, _, _, _}
          when is_binary(function_hover) ->
            Fields.expression_function_hover(
              root,
              path,
              Enum.drop(segments, -1),
              relationships,
              function_hover,
              fn -> sources.() ++ [document || prefix] end,
              extensions,
              bindings,
              compiled_names
            )

          segment
          when elem(segment, 0) in [
                 :expression_argument,
                 :comparison_values,
                 :filter_values,
                 :read_lookup_fields
               ] ->
            Fields.items(
              root,
              path,
              segments,
              fn -> sources.() ++ [document || prefix] end,
              extensions,
              bindings,
              compiled_names
            )

          load
          when elem(load, 0) == :query_load_entry or
                 (is_tuple(load) and elem(load, 0) == :query_fields and elem(load, 1) == :load) ->
            Fields.items(
              root,
              path,
              segments,
              fn -> sources.() ++ [document || prefix] end,
              extensions,
              bindings,
              compiled_names
            )

          _ ->
            Fields.items(root, path, segments, sources, extensions, bindings, compiled_names)
        end

      {{:publication_actions, type, selected}, [root | _path]} ->
        Fields.publication_actions(
          root,
          type,
          selected,
          fn -> sources.() ++ [document || prefix] end,
          extensions,
          bindings
        )

      {:relationship_reference, [root | path]} ->
        path = dsl_path(path)

        container =
          declaration_container(
            scope(root),
            root,
            path,
            extensions,
            bindings,
            sources,
            document
          )

        if Enum.any?(containers(container, path), &match?(%{args: [:relationship]}, &1)) do
          Fields.items(
            root,
            [],
            [{:relationship_target, [], :symbol}],
            fn -> sources.() ++ [document || prefix] end,
            extensions,
            bindings,
            compiled_names
          )
        else
          []
        end

      {{:policy_completion, segments}, [root | path]} ->
        policy_items(
          root,
          path,
          segments,
          fn -> sources.() ++ [document || prefix] end,
          extensions,
          bindings,
          compiled_names
        )

      {{:field_policy_fields, selected}, [root | _path]} ->
        Fields.field_policy_items(
          root,
          selected,
          fn -> sources.() ++ [document || prefix] end,
          extensions,
          bindings
        )

      {:policy_source_resource, [root | _path]} ->
        [{:modules, :resource}]
        |> expand_project_names(document || prefix, root, sources, compiled_names)
        |> Enum.uniq_by(& &1.label)
        |> Enum.sort_by(& &1.label)

      {{:policy_selector_resources, selected}, [root | _path]} ->
        [{:modules, :resource}]
        |> expand_project_names(document || prefix, root, sources, compiled_names)
        |> Enum.reject(&(&1.label in selected))
        |> Enum.uniq_by(& &1.label)
        |> Enum.sort_by(& &1.label)

      {{:policy_action_types, selected}, [_root | _path]} ->
        for action_type <- Ash.Resource.Actions.types(),
            type = Atom.to_string(action_type),
            type not in selected,
            do: item(":" <> type, 12, ":" <> type)

      {{:policy_source_relationships, resource}, [_root | _path]} ->
        Fields.items(
          resource,
          [],
          [{:relationship_target, [], :symbol}],
          fn -> sources.() ++ [document || prefix] end,
          extensions,
          bindings,
          compiled_names
        )

      {{:declared_aggregate_target, relationships, spelling}, [root | _path]} ->
        Fields.items(
          root,
          [],
          [{:aggregate_target, relationships, spelling}],
          sources,
          extensions,
          bindings,
          compiled_names
        )

      {{:signal_argument_value, module, signal, argument, action, {spelling, depth}},
       [root | _path]} ->
        if scope(root) == :resource do
          project = Parser.project_declarations(sources.() ++ [document || prefix])
          values = Signals.argument_values(module, signal, argument, project, depth)

          Fields.literal_items(values, spelling, []) ++
            signal_value_helpers(spelling, depth, action)
        else
          []
        end

      {{:listener_signal_fields, module, signal}, [root | _path]} ->
        if scope(root) == :resource do
          signal_catalog(sources.() ++ [document || prefix])
          |> then(&Signals.listener_field_names(module, signal, &1))
          |> Enum.map(&signal_symbol_item/1)
        else
          []
        end

      {{:listener_action, option, listener}, [root | _path]} ->
        if scope(root) == :resource do
          sources = fn -> sources.() ++ [document || prefix] end
          Fields.listener_action_items(root, listener, option, sources, extensions, bindings)
        else
          []
        end

      {{:listener_mapping_keys, module, signal, key, listener, spelling, selected},
       [root | _path]} ->
        if scope(root) == :resource do
          sources = fn -> sources.() ++ [document || prefix] end

          signal_fields =
            Signals.listener_field_names(module, signal, signal_catalog(sources.()))

          names =
            Fields.listener_mapping_names(root, listener, key, sources, extensions, bindings) --
              selected

          if spelling == :tuple_key do
            Enum.map(names, &signal_symbol_item/1)
          else
            signal_key_items(names, spelling) ++
              (names |> Enum.filter(&(&1 in signal_fields)) |> Enum.map(&signal_symbol_item/1))
          end
        else
          []
        end

      {:signal_result_fields, [root | path]} ->
        if scope(root) == :resource do
          signal_result_names(
            root,
            path,
            sources.() ++ [document || prefix],
            extensions,
            bindings
          )
          |> Enum.map(&signal_symbol_item/1)
        else
          []
        end

      {{:signal_payload_keys, module, signal, key, action, spelling, selected}, [root | path]} ->
        if scope(root) == :resource do
          sources = fn -> sources.() ++ [document || prefix] end
          catalog = signal_catalog(sources.())
          names = Signals.argument_names(module, signal, catalog) -- selected

          fields =
            cond do
              spelling == :tuple_key || key != "fields" ->
                []

              action == "action" ->
                signal_result_names(root, path, sources.(), extensions, bindings)
                |> Enum.filter(&(&1 in names))
                |> Enum.map(&signal_symbol_item/1)

              action in ["create", "update", "destroy"] ->
                symbols =
                  MapSet.new(names, fn name ->
                    ":" <> if(Identifier.field?(name), do: name, else: Jason.encode!(name))
                  end)

                Fields.items(
                  root,
                  path,
                  [:attribute_field],
                  sources,
                  extensions,
                  bindings,
                  compiled_names
                )
                |> Enum.filter(&MapSet.member?(symbols, &1.label))

              true ->
                []
            end

          signal_key_items(names, spelling) ++ fields
        else
          []
        end

      {:signal_modules, [root | _path]} ->
        if scope(root) in [:resource, :domain] do
          sources.()
          |> Kernel.++([document || prefix])
          |> Parser.project_declarations()
          |> Signals.catalog()
          |> Signals.module_names()
          |> Enum.map(&item(&1, 9, &1))
        else
          []
        end

      {{:signal_phase, module, signal}, [root | _path]} ->
        if scope(root) == :resource do
          sources.()
          |> Kernel.++([document || prefix])
          |> signal_catalog()
          |> then(&Signals.phases(module, signal, &1))
          |> Enum.map(&signal_symbol_item/1)
        else
          []
        end

      {{:signal_names, signal_module}, [root | _path]} ->
        if scope(root) in [:resource, :domain] do
          catalog =
            (sources.() ++ [document || prefix])
            |> Parser.project_declarations()
            |> Signals.catalog()

          for name <- Signals.names(signal_module, catalog) do
            symbol = ":" <> if(Identifier.name?(name), do: name, else: Jason.encode!(name))
            item(symbol, 12, symbol)
          end
        else
          []
        end

      {{:use_extension, key, spelling, selected}, [root | _path]} ->
        selected = MapSet.new(selected, &fragment_module_name/1)

        modules =
          if spelling == :bare do
            for module <- Declarations.use_option_modules(scope(root), key, extensions),
                name = inspect(module),
                not MapSet.member?(selected, name),
                do: item(name, 9, name)
          else
            []
          end

        embedded =
          if scope(root) == :resource and key == "data_layer",
            do: [item(":embedded", 12, ":embedded")],
            else: []

        Enum.sort_by(embedded ++ modules, & &1.label)

      {{:fragment_modules, selected}, [root | _path]} ->
        target = scope(root)
        kind = Atom.to_string(target)

        project =
          Parser.project_declarations(sources.()) ++
            completion_document_nodes(document, prefix, root)

        declared =
          for %Parser.Node{name: "fragment", arguments: [name, "for", host]} <- project,
              into: %{},
              do: {fragment_module_name(name), host}

        local = for {name, ^kind} <- declared, do: name

        compiled =
          case compiled_names.() do
            %{fragment: lookup} when is_function(lookup, 1) -> lookup.(target)
            _ -> []
          end

        excluded =
          [List.first(root.arguments) | selected] |> Enum.map(&fragment_module_name/1)

        compiled =
          compiled
          |> Enum.map(&fragment_module_name/1)
          |> Enum.reject(&Map.has_key?(declared, &1))

        (local ++ compiled)
        |> Enum.uniq()
        |> Enum.reject(&(&1 in excluded))
        |> Enum.sort()
        |> Enum.map(&item(&1, 9, &1))

      {{:pipelines, selected}, [root | _path]} ->
        if scope(root) == :resource do
          document_nodes = completion_document_nodes(document, prefix, root)

          Fields.pipeline_items(
            root,
            Parser.project_declarations(sources.()) ++ document_nodes,
            selected
          )
        else
          []
        end

      {{:filter_keys, selectors}, [root | path]} ->
        Fields.filter_items(
          root,
          path,
          selectors,
          sources,
          extensions,
          bindings,
          compiled_names
        )

      {{:relationship_hops, hops, relationship}, [root | _path]} ->
        Fields.relationship_hop_items(
          root,
          relationship,
          hops,
          fn -> sources.() ++ [document || prefix] end,
          extensions,
          bindings
        )

      {{:reactor_reference, kind}, [root | _] = path} ->
        document_nodes = completion_document_nodes(document || prefix, prefix, root)
        project = Parser.project_declarations(sources.()) ++ document_nodes
        Fields.reactor_reference_items(kind, path, project)

      {{:reactor_inputs, target, step}, [root | _path]} ->
        document_nodes = completion_document_nodes(document || prefix, prefix, root)
        project = Parser.project_declarations(sources.()) ++ document_nodes
        Fields.reactor_input_items(target, step, root, project)

      {:reactor_module, [root | _path]} ->
        [{:modules, :reactor}]
        |> expand_project_names(document || prefix, root, sources, compiled_names)
        |> Enum.uniq_by(& &1.label)
        |> Enum.sort_by(& &1.label)

      {{:temporal_keys, slot, relationship}, [root | _path]} ->
        project =
          Parser.project_declarations(sources.()) ++
            completion_document_nodes(document || prefix, prefix, root)

        Fields.temporal_key_items(root, relationship, slot, project)

      {{:relationship_attributes, target, relationship}, [root | _path]} ->
        Fields.relationship_attribute_items(
          root,
          relationship,
          target,
          fn -> sources.() ++ [document || prefix] end,
          extensions,
          bindings
        )

      {{:relationship_read, selection, relationship}, [root | _path]} ->
        Fields.relationship_read_items(
          root,
          relationship,
          selection,
          fn -> sources.() ++ [document || prefix] end,
          extensions,
          bindings
        )

      {:identity_names, [root | _path]} ->
        if scope(root) == :resource do
          project =
            Parser.project_declarations(sources.()) ++
              completion_document_nodes(document, prefix, root)

          Fields.identity_items(root, project)
        else
          []
        end

      {{:interface_targets, kind, target}, _path} ->
        Fields.interface_target_items(
          target,
          kind,
          fn -> sources.() ++ [document || prefix] end,
          extensions,
          bindings
        )

      {{:interface_defaults, _, _, _} = context, [root | _path]} ->
        interface_default_items(
          context,
          root,
          prefix,
          extensions,
          bindings,
          sources,
          document,
          compiled_names,
          registry
        )

      {{:interface_lookup, target, definition, selected}, [root | _path]} ->
        declarations =
          matching_declarations(root, completion_document_nodes(document, prefix, root))

        Fields.interface_lookup_items(
          target,
          definition,
          selected,
          declarations,
          fn -> sources.() ++ [document || prefix] end,
          extensions,
          bindings
        )

      {{:interface_args, kind, target, definition, role, selected}, [root | _path]} ->
        declarations =
          matching_declarations(root, completion_document_nodes(document, prefix, root))

        Fields.interface_argument_items(
          target,
          kind,
          definition,
          role,
          selected,
          declarations,
          fn -> sources.() ++ [document || prefix] end,
          extensions,
          bindings
        )

      {{:schema_list_element, position, {_spelling, selected} = list}, [root | path]} ->
        normalized = dsl_path(path)

        container =
          declaration_container(
            scope(root),
            root,
            normalized,
            extensions,
            bindings,
            sources,
            document
          )

        types = slot_types(container, normalized, position)

        case list_value_items(types, list) do
          [] ->
            Fields.attribute_items(
              root,
              path,
              position,
              selected,
              fn -> sources.() ++ List.wrap(document) end,
              extensions,
              bindings
            )

          items ->
            expand_project_names(items, prefix, root, sources, compiled_names)
        end

      {{:list_element, position, selected}, [root | path]} ->
        Fields.attribute_items(
          root,
          path,
          position,
          selected,
          fn -> sources.() ++ List.wrap(document) end,
          extensions,
          bindings
        )

      {mode, [root | path]} ->
        {scope, path} = {scope(root), dsl_path(path)}

        container =
          keyword_container ||
            declaration_container(scope, root, path, extensions, bindings, sources, document)

        {mode, behavior_items} =
          case mode do
            {:behavior_or_options, kind} ->
              {:options, behavior_name_items(registry, kind)}

            mode ->
              {mode, []}
          end

        editor_sources = fn -> sources.() ++ [document || prefix] end

        container
        |> scoped_items(root, path, mode, editor_sources)
        |> scope_listener_options(root, path, mode, editor_sources, extensions, bindings)
        |> Enum.concat(root_options(scope, path, mode))
        |> Enum.concat(behavior_items)
        |> expand_project_names(prefix, root, sources, compiled_names)
        |> Enum.uniq_by(& &1.label)
        |> Enum.sort_by(& &1.label)

      _ ->
        []
    end
    |> relative_modules(scope, relative?)
    |> alias_modules(scope, relative?)
    |> sort_input_edits(sort_edit)
  end

  defp sort_input_edit(document, _prefix, cursor) when is_binary(document) and is_integer(cursor),
    do: Parser.sort_input_edit(document, cursor)

  defp sort_input_edit(document, prefix, _cursor) do
    text =
      if is_binary(document) and String.starts_with?(document, prefix), do: document, else: prefix

    Parser.sort_input_edit(text, byte_size(prefix))
  end

  defp quoted_sort_context?({{:expression, segments}, _}), do: quoted_sort_segments?(segments)

  defp quoted_sort_context?({{:interface_defaults, _, _, {:resource_options, _, segments}}, _}),
    do: quoted_sort_segments?(segments)

  defp quoted_sort_context?(_context), do: false

  defp quoted_sort_segments?(segments),
    do: Enum.any?(segments, &match?({:quoted_sort_fields, _}, &1))

  defp sort_input_edits(items, nil), do: items

  defp sort_input_edits(items, edit) do
    Enum.map(items, fn item ->
      suffix =
        case item.kind do
          10 -> if(edit.followed_by_dot?, do: "", else: ".")
          _ -> if(edit.closed?, do: "", else: ~s("))
        end

      item = Map.put(item, :textEdit, %{range: edit.range, newText: item.insertText <> suffix})

      if edit.raw_prefix != edit.decoded_prefix and
           String.starts_with?(item.label, edit.decoded_prefix) do
        Map.put(
          item,
          :filterText,
          edit.raw_prefix <> String.replace_prefix(item.label, edit.decoded_prefix, "")
        )
      else
        item
      end
    end)
  end

  defp fragment_module_name(name) when is_binary(name),
    do: String.replace_prefix(name, "Elixir.", "")

  defp fragment_module_name({:reference, parts}), do: Enum.join(parts, ".")
  defp fragment_module_name(_name), do: nil

  defp signal_catalog(sources), do: sources |> Parser.project_declarations() |> Signals.catalog()

  defp signal_result_names(root, path, sources, extensions, bindings) do
    case Enum.find(path, &(&1.name == "action")) do
      nil ->
        []

      action ->
        project = Parser.project_declarations(sources)

        root
        |> Fields.emitter_result_fields(action, project, extensions, bindings)
        |> Map.keys()
        |> Enum.sort()
    end
  end

  defp signal_symbol_item(name) do
    symbol = ":" <> if(Identifier.field?(name), do: name, else: Jason.encode!(name))
    item(symbol, 12, symbol)
  end

  defp signal_key_items(names, :entry) do
    for name <- names do
      text = if Identifier.field?(name), do: name, else: Jason.encode!(name)
      item(text, 10, text <> ": ")
    end
  end

  defp signal_key_items(names, :tuple_key), do: Enum.map(names, &signal_symbol_item/1)
  defp signal_key_items(_names, :symbol), do: []

  defp dsl_path(path), do: Enum.reject(path, &(&1.name == "dsl"))

  defp schema_list_available?(container, path, {{:schema_list_element, position, list}, _}) do
    container |> slot_types(path, position) |> list_value_items(list) != []
  end

  defp schema_list_available?(_container, _path, _fallback), do: false

  defp positional_list?(
         {{:keyword_option_keys, _, []}, _},
         {{kind, position, _}, _},
         path
       )
       when kind in [:list_element, :schema_list_element],
       do: Fields.attribute_list_mode(path, position) != nil

  defp positional_list?(_candidate, {{kind, _}, _path}, _current_path)
       when kind in [:pipelines, :fragment_modules],
       do: true

  defp positional_list?(_candidate, {{:expression, [{:publication_topic, _}]}, _}, _path),
    do: true

  defp positional_list?(_candidate, {{:use_extension, _, _, _}, _path}, _current_path), do: true

  defp positional_list?(_candidate, _fallback, _path), do: false

  defp alias_modules(items, {_, [_ | _] = path}, false) do
    case List.last(path) do
      %Parser.Node{completion_aliases: aliases} when map_size(aliases) > 0 ->
        items
        |> Enum.concat(aliased_types(items, aliases))
        |> Enum.flat_map(&module_spellings(&1, aliases))
        |> Enum.uniq_by(& &1.label)

      _ ->
        items
    end
  end

  defp alias_modules(items, _context, _relative?), do: items

  defp aliased_types(items, aliases) do
    if Enum.any?(items, &(&1.kind == @type_kind)) do
      for target <- aliases |> Map.values() |> Enum.uniq() |> Enum.sort(),
          Types.module(target),
          do: item(target, @type_kind, target)
    else
      []
    end
  end

  defp module_spellings(%{label: name, insertText: name, kind: kind} = item, aliases)
       when kind in [9, @type_kind] do
    if Parser.module_name?(name) do
      for spelling <- Aliases.completion_names(name, aliases),
          do: %{item | label: spelling, insertText: spelling}
    else
      [item]
    end
  end

  defp module_spellings(item, _aliases), do: [item]

  defp relative_modules(items, _context, false), do: items

  defp relative_modules(items, {_, [%Parser.Node{arguments: [module | _]} | _]}, true)
       when is_binary(module) do
    prefix = module <> "."

    for %{label: label, kind: kind} = item <- items,
        kind in [9, @type_kind],
        String.starts_with?(label, prefix) do
      name = @relative_module_prefix <> String.replace_prefix(label, prefix, "")
      %{item | label: name, insertText: name}
    end
  end

  defp relative_modules(_items, _context, true), do: []

  defp schema_behavior_context(
         _path,
         _position,
         _value,
         {{:interface_defaults, _, _, {:resource_behavior, _, _}}, _} = fallback,
         _extensions,
         _bindings,
         _sources,
         _document,
         _registry
       ),
       do: fallback

  defp schema_behavior_context(
         [root | path],
         position,
         value,
         fallback,
         extensions,
         bindings,
         sources,
         document,
         registry
       ) do
    if scope = scope(root) do
      path = dsl_path(path)

      container =
        declaration_container(scope, root, path, extensions, bindings, sources, document)

      registry = scoped_behavior_registry(registry, container)

      types = slot_types(container, path, position)
      {value, types} = structured_behavior_slot(value, types)
      kind = types |> Behaviors.slot_kind(registry) |> cursor_behavior_kind(value, registry)

      case {tuple_tag_context(value, types), Parser.schema_binding_cursor(value), types} do
        {{:tuple_tags, _} = context, _, _} ->
          context

        {_, {spelling, form, depth}, [_ | _] = types} ->
          {:typed_binding, binding_types_at_depth(types, depth), spelling, form}

        _ ->
          case behavior_completion(kind, value, position, fallback, registry) do
            :reactor_module ->
              {:reactor_module, [root | path]}

            {:policy_reference, context} ->
              {context, [root | path]}

            {:builtin_schema_binding, type, spelling} ->
              {:typed_binding, [type], spelling, :value}

            {:behavior_fields, _, _} = context when kind == :policy_check ->
              {{:policy_completion, [context]}, [root | path]}

            {:behavior_fields, _, _} = context ->
              {{:expression, [context]}, [root | path]}

            {:behavior_field_or_option, _, _, _} = context ->
              {{:expression, [context]}, [root | path]}

            {:behavior_scope, segments} when kind == :policy_check ->
              {{:policy_completion, segments}, [root | path]}

            {:behavior_scope, segments} ->
              {{:expression, segments}, [root | path]}

            {:behavior_argument, kind, name, position} = context ->
              case editor_argument_values(
                     registry,
                     kind,
                     name,
                     position,
                     root,
                     path,
                     sources,
                     document,
                     {extensions, bindings}
                   ) do
                [] ->
                  {:scoped_behavior, context, registry}

                values ->
                  {:scoped_behavior, {:behavior_argument_values, kind, name, position, values},
                   registry}
              end

            nil when kind == :policy_check ->
              case fallback do
                {{:expression, segments}, _} -> {{:policy_completion, segments}, [root | path]}
                _ -> nil
              end

            nil ->
              nil

            context ->
              {:scoped_behavior, context, registry}
          end
      end
    end
  end

  defp schema_behavior_context([], _, _, _, _, _, _, _, _), do: nil

  defp tuple_tag_context(value, types) do
    if Parser.cursor_placeholder?(value) do
      case for {:tuple_tag, tag} <- types, uniq: true, do: tag do
        [] -> nil
        tags -> {:tuple_tags, tags}
      end
    end
  end

  defp structured_behavior_slot(value, types) do
    case Parser.structured_behavior_cursor(value) do
      {child, path} ->
        case Enum.flat_map(types, &Behaviors.structured_binding_types(&1, path)) do
          [] -> {value, types}
          nested_types -> {child, nested_types}
        end

      nil ->
        {value, types}
    end
  end

  defp policy_items(root, path, segments, sources, extensions, bindings, compiled_names) do
    selected = Ash.SparkFile.PolicyDiagnostics.selected_resources(path)

    if scope(root) == :domain do
      selected =
        selected || domain_policy_resources(root, segments, sources, extensions, bindings)

      if selected do
        selected
        |> Enum.sort()
        |> Enum.map(
          &Fields.items(&1, path, segments, sources, extensions, bindings, compiled_names)
        )
        |> merge_policy_items(segments)
      else
        []
      end
    else
      root
      |> Fields.policy_resource_contexts(selected, sources)
      |> Enum.map(
        &Fields.items(&1, path, segments, sources, extensions, bindings, compiled_names)
      )
      |> common_items()
    end
  end

  defp domain_policy_resources(root, [{:policy_actions, _, _}], sources, extensions, bindings),
    do: Fields.domain_policy_resources(root, sources, extensions, bindings)

  defp domain_policy_resources(_root, _segments, _sources, _extensions, _bindings), do: nil

  defp merge_policy_items(items, [{:policy_actions, _types, _selected}]) do
    items
    |> Enum.concat()
    |> Enum.uniq_by(& &1.label)
    |> Enum.sort_by(& &1.label)
  end

  defp merge_policy_items(items, _segments), do: common_items(items)

  defp common_items([]), do: []

  defp common_items([items | others]) do
    Enum.reduce(others, items, fn current, common ->
      entries = MapSet.new(current, &{&1.label, &1.kind})
      Enum.filter(common, &MapSet.member?(entries, {&1.label, &1.kind}))
    end)
  end

  defp cursor_behavior_kind({:alternatives, kinds} = alternatives, value, registry) do
    case Parser.behavior_cursor(value, nil) do
      {:behavior_names, nil} ->
        alternatives

      context when is_tuple(context) and tuple_size(context) >= 3 ->
        case Behaviors.matching_kinds(kinds, registry, elem(context, 2)) do
          [kind] -> kind
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp cursor_behavior_kind(kind, _value, _registry), do: kind

  defp behavior_completion(nil, _value, _position, _fallback, _registry), do: nil

  defp behavior_completion({:alternatives, _} = kind, _value, _position, _fallback, _registry),
    do: {:behavior_names, kind}

  defp behavior_completion(kind, value, position, fallback, registry) do
    context = value |> Parser.behavior_cursor(kind) |> resolve_nested_behavior(registry)

    case {context, position, fallback} do
      {{:behavior_names, :calculation}, {:argument, 2}, {:options, path}} ->
        {{:behavior_or_options, :calculation}, path}

      {context, _, _} ->
        context
    end
  end

  defp resolve_nested_behavior({:nested_behavior, kind, name, position, value, path}, registry) do
    with {_key, definition} <- behavior_argument_definition(registry, kind, name, position) do
      types = Behaviors.structured_binding_types(Behaviors.definition_type(definition), path)

      tuple_tag_context(value, types) ||
        behavior_completion(
          types |> Behaviors.slot_kind(registry) |> cursor_behavior_kind(value, registry),
          value,
          nil,
          nil,
          registry
        )
    else
      _ -> nil
    end
  end

  defp resolve_nested_behavior(context, _registry), do: context

  defp slot_types(container, path, position) do
    case containers(container, path) do
      [] ->
        case {position, List.pop_at(path, -1)} do
          {{:argument, 0}, {setter, owner_path}} when not is_nil(setter) ->
            schemas = Enum.map(containers(container, owner_path), & &1.schema)
            Map.get(Behaviors.setter_schema_types(schemas, setter.name), position, [])

          _ ->
            []
        end

      matching ->
        case position do
          {:option, key} ->
            matching
            |> option_definitions(key)
            |> Enum.map(&Behaviors.definition_type/1)

          _ ->
            entities = for %{entity: entity} <- matching, do: entity
            Map.get(Behaviors.entity_schema_types(entities), position, [])
        end
    end
  end

  defp declaration_container(scope, root, path, extensions, bindings, sources, document) do
    document_nodes = if document, do: Parser.project_declarations([document]), else: []
    roots = [root | matching_declarations(root, document_nodes)]

    available =
      Declarations.completion_extensions(
        scope,
        extensions,
        roots,
        document_nodes,
        bindings,
        :selected
      )

    container = root_container(available, scope)

    if Enum.any?(roots, &(Parser.resource_fragments(&1) != [])) or
         containers(container, path) == [] do
      project = Parser.project_declarations(sources.()) ++ document_nodes
      roots = Enum.uniq(roots ++ matching_declarations(root, project))

      available =
        Declarations.completion_extensions(scope, extensions, roots, project, bindings, :selected)

      root_container(available, scope)
    else
      container
    end
  end

  defp completion_document_nodes(nil, _prefix, _root), do: []

  defp completion_document_nodes(document, prefix, root) do
    nodes = Parser.project_declarations([document])

    if matching_declarations(root, nodes) == [] && String.starts_with?(document, prefix) do
      # Keep the current declaration when the incomplete value can be repaired.
      # Other parse failures can still leave declarations below the cursor usable.
      nodes ++
        Parser.project_declarations([
          scope_inventory_document(document, prefix),
          without_cursor_line(document, prefix)
        ])
    else
      nodes
    end
  end

  defp scoped_action_completion_sources(
         root,
         [%Parser.Node{name: section} | _],
         document,
         prefix,
         sources
       )
       when section in ["changes", "pipelines", "preparations", "validations"] and
              is_binary(document) do
    fn ->
      nodes = Parser.project_declarations([document])

      if matching_declarations(root, nodes) == [] && String.starts_with?(document, prefix) do
        repaired = scope_inventory_document(document, prefix)
        [repaired, without_cursor_line(document, prefix), document | sources.()]
      else
        [document | sources.()]
      end
    end
  end

  defp scoped_action_completion_sources(_root, _path, _document, _prefix, sources), do: sources

  defp scope_inventory_document(document, prefix) do
    # Preserve action and validation options after an unfinished atom.
    if String.ends_with?(prefix, ":") do
      String.replace_prefix(document, prefix, prefix <> "__ash_spark_completion__")
    else
      document
    end
  end

  defp without_cursor_line(document, prefix) do
    leading = prefix |> String.split("\n") |> Enum.drop(-1)
    suffix = String.replace_prefix(document, prefix, "")
    trailing = suffix |> String.split("\n", parts: 2) |> Enum.drop(1)
    Enum.join(leading ++ trailing, "\n")
  end

  defp matching_declarations(root, nodes) do
    Enum.filter(nodes, &(&1.name == root.name and &1.arguments == root.arguments))
  end

  defp expand_project_names(items, prefix, root, sources, compiled_names) do
    {references, items} = Enum.split_with(items, &match?({:modules, _}, &1))
    groups = Enum.map(references, &elem(&1, 1))
    groups = if Enum.any?(items, &(&1.kind == @type_kind)), do: [:type | groups], else: groups

    names =
      case groups do
        [] ->
          %{}

        groups ->
          spark = Parser.project_names([prefix | sources.()], Enum.uniq(groups))

          if Enum.any?(groups, &(&1 in [:resource, :domain, :reactor])) do
            compiled = Map.take(compiled_names.(), groups)

            Map.merge(spark, compiled, fn _group, source, external ->
              modules = if is_function(external, 0), do: external.(), else: external
              Enum.uniq(source ++ modules)
            end)
          else
            spark
          end
      end

    items ++
      Enum.flat_map(names, fn
        {:type, types} ->
          types
          |> Enum.reject(&self_subtype?(&1, root))
          |> Enum.map(&item(&1, @type_kind, &1))

        {:resource, resources} when root.name == "resource" ->
          Enum.map(["__MODULE__" | resources], &item(&1, 9, &1))

        {_, modules} ->
          Enum.map(modules, &item(&1, 9, &1))
      end)
  end

  defp self_subtype?(name, %Parser.Node{name: "new_type", arguments: [name | _]}), do: true
  defp self_subtype?(_, _), do: false

  defp schema_binding_items(bindings, [], spelling, _form), do: binding_items(bindings, spelling)

  defp schema_binding_items(bindings, types, spelling, form) do
    bindings
    |> Enum.filter(fn {_name, value} ->
      candidate = if form == :module_with_options, do: {value, []}, else: value

      emittable_binding?(candidate) &&
        Enum.any?(types, &Behaviors.binding_compatible?(candidate, &1))
    end)
    |> Map.new()
    |> binding_items(spelling)
  end

  defp binding_types_at_depth(types, 0), do: types

  defp binding_types_at_depth(types, depth),
    do: binding_types_at_depth(Behaviors.list_binding_types(types), depth - 1)

  defp emittable_binding?(value) do
    Macro.escape(value)
    true
  rescue
    ArgumentError -> false
  end

  defp binding_items(bindings, spelling) do
    bindings
    |> Map.keys()
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.sort()
    |> Enum.map(fn name -> item(name, 18, binding_text(name, spelling)) end)
  end

  defp binding_text(name, :quoted) do
    encoded = Jason.encode!(name)
    binary_part(encoded, 1, byte_size(encoded) - 2)
  end

  defp binding_text(name, :bare) do
    if Ash.SparkFile.Identifier.name?(name) &&
         name not in ["true", "false", "nil", "do", "end", "cond", "not"] do
      name
    else
      Jason.encode!(name)
    end
  end

  defp constant_typed_contexts({mode, _}, _prefix, _document, _cursor_end)
       when is_tuple(mode) and elem(mode, 0) in [:type_constraints, :typed_default],
       do: {nil, []}

  defp constant_typed_contexts(_context, prefix, document, cursor_end)
       when is_binary(document) do
    cursor_end = cursor_end || if String.starts_with?(document, prefix), do: byte_size(prefix)

    if String.contains?(prefix, "@") and is_integer(cursor_end) and cursor_end >= 0 and
         cursor_end <= byte_size(document) do
      suffix = binary_part(document, cursor_end, byte_size(document) - cursor_end)
      Parser.constant_typed_contexts(prefix, suffix)
    else
      {nil, []}
    end
  end

  defp constant_typed_contexts(_context, _prefix, _document, _cursor_end), do: {nil, []}

  defp constant_typed_items(
         contexts,
         prefix,
         extensions,
         bindings,
         sources,
         document,
         compiled_names,
         registry
       ) do
    contexts
    |> Enum.map(fn
      {{:interface_defaults, _, _, _} = context, [root | _]} ->
        interface_default_items(
          context,
          root,
          prefix,
          extensions,
          bindings,
          sources,
          document,
          compiled_names,
          registry
        )

      {mode, [root | path]} ->
        path = dsl_path(path)

        container =
          declaration_container(scope(root), root, path, extensions, bindings, sources, document)

        container
        |> scoped_items(root, path, mode, fn -> sources.() ++ [document] end)
        |> expand_project_names(prefix, root, sources, compiled_names)
    end)
    |> Enum.map(&Map.new(&1, fn item -> {item.label, item} end))
    |> Enum.reduce(fn items, shared ->
      Map.intersect(shared, items, fn _, item, _ -> item end)
    end)
    |> Map.values()
    |> Enum.sort_by(& &1.label)
  end

  defp complete_typed_context(
         {mode, _} = context,
         prefix,
         document,
         cursor_end
       )
       when is_binary(document) and is_tuple(mode) and
              elem(mode, 0) in [:type_constraints, :typed_default] do
    cursor_end = cursor_end || if String.starts_with?(document, prefix), do: byte_size(prefix)

    if is_integer(cursor_end) and cursor_end >= 0 and cursor_end < byte_size(document) do
      suffix = binary_part(document, cursor_end, byte_size(document) - cursor_end)
      Parser.whole_typed_context(prefix, suffix) || context
    else
      context
    end
  end

  defp complete_typed_context(context, _prefix, _document, _cursor_end), do: context

  defp scoped_items(
         container,
         _root,
         path,
         {:typed_default, key, {spelling, depth}, form},
         sources
       ) do
    entity_path = if form == :block, do: Enum.drop(path, -1), else: path
    catalog = sources.() |> Parser.project_declarations() |> Types.catalog()
    node = List.last(entity_path)

    values =
      for %{entity: entity} <- containers(container, entity_path),
          Keyword.has_key?(entity.schema, String.to_existing_atom(key)),
          value <-
            Types.finite_values(
              Types.declaration_type(node, entity),
              Types.declaration_constraints(node),
              catalog,
              depth
            ),
          do: value

    if values == [] do
      mode = if form == :block, do: {:block_value, key}, else: {:value, key}
      path_items(container, path, mode)
    else
      Fields.literal_items(values, spelling, [])
    end
  end

  defp scoped_items(
         container,
         root,
         path,
         {:type_constraints, {kind, constraint_path, selector}},
         sources
       ) do
    path = if match?(%{name: "constraints"}, List.last(path)), do: Enum.drop(path, -1), else: path

    catalog = sources.() |> Parser.project_declarations() |> Types.catalog()

    container
    |> declaration_types(root, path)
    |> Enum.flat_map(fn reference ->
      schema = Types.constraint_schema(reference, constraint_path, catalog) || []

      case kind do
        :keys ->
          constraint_key_items(schema, selector)

        :list_or_keys ->
          case List.pop_at(constraint_path, -1) do
            {{key, _}, parents} ->
              parent_schema = Types.constraint_schema(reference, parents, catalog) || []

              case nested_list_items(parent_schema, key, selector) do
                [] -> constraint_key_items(schema, [])
                items -> items
              end

            {nil, []} ->
              constraint_key_items(schema, [])
          end

        kind when kind in [:value, :array_element] ->
          {key, spelling} = selector

          Enum.flat_map(option_types([%{schema: schema}], key), fn
            :ash_type -> type_items(spelling)
            type when kind == :value -> value_items_for(type)
            _ -> []
          end)
      end
    end)
  end

  defp scoped_items(container, _root, path, mode, _sources), do: path_items(container, path, mode)

  defp scope_listener_options(items, root, path, mode, sources, extensions, bindings)
       when mode in [:options, :body] or
              (is_tuple(mode) and elem(mode, 0) == :keyword_option_keys) do
    case {scope(root), Enum.reverse(path)} do
      {:resource, [%{name: "on"} = listener, %{name: "from"}, %{name: "signals_in"} | _]} ->
        types = Fields.listener_action_types(root, listener, sources, extensions, bindings)

        Enum.filter(items, fn
          %{kind: 10, label: name} -> listener_option?(name, types)
          _ -> true
        end)

      _ ->
        items
    end
  end

  defp scope_listener_options(items, _root, _path, _mode, _sources, _extensions, _bindings),
    do: items

  defp listener_option?(name, _types) when name in ["signal", "name"], do: false
  defp listener_option?(_name, []), do: true

  defp listener_option?(name, types) when name in ["argument", "batch?"],
    do: "action" in types

  defp listener_option?("inputs", types),
    do: Enum.any?(types, &(&1 in ["create", "update", "destroy"]))

  defp listener_option?(name, types) when name in ["read_action", "args", "get_by"],
    do: Enum.any?(types, &(&1 in ["update", "destroy"]))

  defp listener_option?(_name, _types), do: true

  defp constraint_key_items(schema, used) do
    container_items(%{schema: Keyword.delete(schema, :*)}, :options, nil)
    |> Enum.reject(&(&1.label in used))
  end

  defp declaration_types(_container, %{name: "new_type"} = root, []),
    do: [Types.declaration_type(root, :new_type)]

  defp declaration_types(container, _root, [_ | _] = path) do
    node = List.last(path)

    for %{entity: entity} <- containers(container, path),
        Keyword.has_key?(entity.schema, :constraints),
        do: Types.declaration_type(node, entity)
  end

  defp declaration_types(_container, _root, []), do: []

  defp path_items(root, path, {:block_value, key}) do
    parents = containers(root, Enum.drop(path, -1))

    case option_types(parents, key) do
      [] -> path_items(root, path, :options)
      types -> value_items(types)
    end
  end

  defp path_items(root, path, {:value, key}) do
    root
    |> containers(path)
    |> Enum.reject(& &1[:block_only?])
    |> option_types(key)
    |> value_items()
  end

  defp path_items(root, path, {:array_option, key, spelling}) do
    if :ash_type in option_types(containers(root, path), key), do: type_items(spelling), else: []
  end

  defp path_items(root, path, {:array_argument, index, spelling}) do
    containers = containers(root, path)

    if Enum.any?(containers, &type_argument?(&1, index)) or array_type_setter?(root, path, index),
      do: type_items(spelling),
      else: []
  end

  defp path_items(root, path, {:keyword_option_keys, count, used}) do
    root
    |> keyword_option_containers(path, count)
    |> Enum.flat_map(&container_items(&1, :options, nil))
    |> Enum.reject(&(&1.label in used))
  end

  defp path_items(root, [_ | _] = path, :options) do
    node = List.last(path)

    used =
      MapSet.new(node.option_locations, fn
        {{kind, name}, _, _, _} when kind in [:symbol, :string] -> name
        {name, _, _, _} -> name
      end)

    root
    |> containers(path)
    |> Enum.flat_map(&container_items(&1, :options, node))
    |> Enum.reject(fn item ->
      match?(%{kind: 10, label: _}, item) and MapSet.member?(used, item.label)
    end)
  end

  defp path_items(root, path, mode) do
    root
    |> containers(path)
    |> Enum.flat_map(&container_items(&1, mode, List.last(path)))
  end

  defp keyword_option_containers(root, path, count) do
    root
    |> containers(path)
    |> Enum.filter(fn
      %{block_only?: true} -> false
      %{entity: entity} -> Declarations.entity_options_argument?(entity, count)
      %{schema: [_ | _]} -> count == 1
      _ -> false
    end)
  end

  defp array_type_setter?(root, [_ | _] = path, 0) do
    parents = containers(root, Enum.drop(path, -1))
    :ash_type in option_types(parents, List.last(path).name)
  end

  defp array_type_setter?(_root, _path, _index), do: false

  defp type_argument?(%{args: args}, index) do
    case Enum.at(args, index) do
      :type -> true
      {:optional, :type, _} -> true
      {:optional, :type} -> true
      _ -> false
    end
  end

  defp type_argument?(_container, _index), do: false

  defp scoped_behavior_registry(registry, container) do
    extensions = Map.get(container, :active_extensions, [])

    {registry, _errors} = Behaviors.with_extensions(registry, extensions)
    registry
  end

  defp behavior_registry(registrations) do
    case Behaviors.new(registrations) do
      {:ok, registry} -> registry
      {:error, _} -> %{}
    end
  end

  defp behavior_name_items(registry, {:alternatives, kinds}) do
    for(kind <- kinds, suggestion <- behavior_name_items(registry, kind), do: {kind, suggestion})
    |> Enum.group_by(fn {_kind, suggestion} -> suggestion.label end)
    |> Enum.flat_map(fn
      {_label, [{_kind, suggestion}]} ->
        [suggestion]

      {label, entries} ->
        case Behaviors.matching_kinds(kinds, registry, label) do
          [_kind] ->
            [{_, suggestion} | _] = entries
            [suggestion]

          _ ->
            for {kind, suggestion} <- entries,
                qualified = Behaviors.qualified_helper(registry, kind, label) do
              insert_text = String.replace_prefix(suggestion.insertText, label, qualified)
              %{suggestion | label: qualified, insertText: insert_text}
            end
        end
    end)
    |> Enum.uniq_by(& &1.label)
    |> Enum.sort_by(& &1.label)
  end

  defp behavior_name_items(registry, kind) do
    zero_arity = Behaviors.zero_arity_builtins(kind)
    docs = builtin_hover_docs(Behaviors.builtins_module(kind))

    for name <- Behaviors.names(registry, kind) do
      case Behaviors.resolve(registry, kind, name) do
        nil ->
          suggestion =
            if MapSet.member?(zero_arity, name),
              do: item(name, 3, name <> "()"),
              else: call_snippet(name, "$0")

          Map.merge(suggestion, Map.get(docs, name, %{}))

        %{arguments: arguments} ->
          required = Enum.filter(arguments, fn {_name, definition} -> definition[:required] end)
          named? = Enum.take(arguments, length(required)) != required

          placeholders =
            required
            |> Enum.with_index(1)
            |> Enum.map_join(", ", fn {{argument, _}, index} ->
              placeholder = "$" <> "{#{index}:#{argument}}"
              if named?, do: "#{argument}: #{placeholder}", else: placeholder
            end)

          signature =
            Enum.map_join(arguments, ", ", fn {argument, definition} ->
              if definition[:required], do: to_string(argument), else: "[#{argument}]"
            end)

          call_snippet(name, placeholders)
          |> Map.put(:detail, "#{name}(#{signature})")
      end
    end
  end

  defp builtin_hover_docs(nil), do: %{}

  defp builtin_hover_docs(module) do
    case Code.fetch_docs(module) do
      {:docs_v1, _, _, _, _, _, docs} ->
        for {{kind, name, _arity}, _, signatures, documentation, _} <- docs,
            kind in [:function, :macro],
            signatures != [],
            documentation != :hidden,
            reduce: %{} do
          acc ->
            entry = %{detail: Enum.join(signatures, "\n")}
            doc = if is_map(documentation), do: documentation["en"]

            Map.put_new(
              acc,
              Atom.to_string(name),
              if(doc, do: Map.put(entry, :documentation, doc), else: entry)
            )
        end

      _ ->
        %{}
    end
  end

  defp editor_argument_values(
         registry,
         kind,
         name,
         position,
         root,
         path,
         sources,
         document,
         {extensions, bindings}
       ) do
    with %{editor: editor} when not is_nil(editor) <- Behaviors.resolve(registry, kind, name),
         Code.ensure_loaded?(editor) and
           function_exported?(editor, :spark_file_argument_values, 2),
         {key, _} <- behavior_argument_definition(registry, kind, name, position) do
      project = Parser.project_declarations(List.wrap(document) ++ sources.())

      editor.spark_file_argument_values(key, %{
        root: root,
        path: path,
        project: project,
        shared_change_callers: fn ->
          Fields.shared_change_callers(root, path, project, extensions, bindings)
        end
      })
    else
      _ -> []
    end
  end

  defp signal_value_helpers(:bare, depth, action) do
    templates = [
      call_snippet("arg", "${1::argument}", "Reads an argument of the emitting action."),
      call_snippet("actor", "${1::key}", "Reads a value from the actor running the action.")
    ]

    if depth == 0 && action in ["update", "destroy"] do
      templates ++
        [call_snippet("previous", "${1::field}", "Reads an attribute before the action.")]
    else
      templates
    end
  end

  defp signal_value_helpers(_spelling, _depth, _action), do: []

  defp call_snippet(name, body, documentation \\ nil) do
    name
    |> item(3, name <> "(" <> body <> ")", documentation)
    |> Map.put(:insertTextFormat, 2)
  end

  defp registered_behavior_argument_items(registry, kind, name, {:remaining, positional, named}) do
    if registration = Behaviors.resolve(registry, kind, name) do
      remaining = Enum.drop(registration.arguments, positional)

      keys =
        for {key, definition} <- remaining, Atom.to_string(key) not in named do
          text = Atom.to_string(key)
          item(text, 10, text <> ": ", definition[:doc])
        end

      case {named, remaining} do
        {[], [{_key, definition} | _]} -> keys ++ behavior_parameter_items(registry, definition)
        _ -> keys
      end
    else
      []
    end
  end

  defp registered_behavior_argument_items(registry, kind, name, position) do
    case behavior_argument_definition(registry, kind, name, position) do
      {_key, definition} -> behavior_parameter_items(registry, definition)
      nil -> []
    end
  end

  defp registered_behavior_list_items(registry, kind, name, position, list) do
    case behavior_argument_definition(registry, kind, name, position) do
      {_key, definition} ->
        types = [Behaviors.definition_type(definition)]

        case list_value_items(types, list) do
          [] ->
            types
            |> Behaviors.list_binding_types()
            |> Behaviors.slot_kind(registry)
            |> case do
              nil -> []
              nested_kind -> behavior_name_items(registry, nested_kind)
            end

          items ->
            items
        end

      nil ->
        []
    end
  end

  defp behavior_parameter_items(registry, definition) do
    type = Behaviors.definition_type(definition)

    if kind = Behaviors.slot_kind([type], registry),
      do: behavior_name_items(registry, kind),
      else: value_items([type])
  end

  defp registered_behavior_binding_items(
         registry,
         kind,
         name,
         position,
         bindings,
         spelling,
         path
       ) do
    case behavior_argument_definition(registry, kind, name, position) do
      {_key, definition} ->
        case Behaviors.structured_binding_types(Behaviors.definition_type(definition), path) do
          [] -> []
          types -> schema_binding_items(bindings, types, spelling, :value)
        end

      nil ->
        []
    end
  end

  defp behavior_argument_definition(registry, kind, name, position) do
    if registration = Behaviors.resolve(registry, kind, name) do
      case position do
        {:remaining, index, []} ->
          Enum.at(registration.arguments, index)

        {:argument, index} ->
          Enum.at(registration.arguments, index)

        {:option, name} ->
          Enum.find(registration.arguments, fn {key, _} -> Atom.to_string(key) == name end)
      end
    end
  end

  defp option_types(containers, key) do
    for container <- containers, config <- option_definitions([container], key) do
      case {container, config[:type], key} do
        {%{entity: %{target: Ash.Notifier.PubSub.Publication}}, :any, returns}
        when returns in ["returns", {:symbol, "returns"}, {:string, "returns"}] ->
          :ash_type

        {_, {:spark_type, Ash.Type, :builtins, _}, _} ->
          :ash_type

        {_, type, _} ->
          type
      end
    end
  end

  defp option_definitions(containers, key) do
    for container <- containers,
        {name, config} <- container.schema,
        name = Atom.to_string(name),
        key in [name, {:symbol, name}, {:string, name}],
        do: config
  end

  defp interface_default_items(
         {:interface_defaults, target, definition, {kind, keys, detail}},
         root,
         prefix,
         extensions,
         bindings,
         sources,
         document,
         compiled_names,
         registry
       ) do
    declarations =
      matching_declarations(root, completion_document_nodes(document, prefix, root))

    {hosts, schema, private_arguments} =
      Fields.interface_default_context(
        target,
        definition,
        declarations,
        fn -> sources.() ++ [document || prefix] end,
        extensions,
        bindings
      )

    case kind do
      :private_arguments ->
        if interface_default_key?(schema, keys) do
          Fields.interface_private_argument_items(private_arguments, detail, fn ->
            sources.() ++ [document || prefix]
          end)
        else
          []
        end

      :resource_behavior ->
        if interface_default_key?(schema, keys) do
          container =
            declaration_container(
              scope(root),
              root,
              [],
              extensions,
              bindings,
              sources,
              document
            )

          registry = scoped_behavior_registry(registry, container)

          case resolve_nested_behavior(detail, registry) do
            {:behavior_names, kind} ->
              behavior_name_items(registry, kind)

            {:behavior_argument, kind, name, position} ->
              registered_behavior_argument_items(registry, kind, name, position)

            {:behavior_list_argument, kind, name, position, list} ->
              registered_behavior_list_items(registry, kind, name, position, list)

            {:behavior_binding, kind, name, position, spelling, path} ->
              registered_behavior_binding_items(
                registry,
                kind,
                name,
                position,
                bindings,
                spelling,
                path
              )

            {:typed_binding, types, spelling, form} ->
              schema_binding_items(bindings, types, spelling, form)

            _ ->
              []
          end
        else
          []
        end

      :resource_options ->
        if interface_default_key?(schema, keys) do
          if detail == [:cast_type] do
            type_items(:symbol)
            |> expand_project_names(prefix, root, sources, compiled_names)
            |> Enum.uniq_by(& &1.label)
            |> Enum.sort_by(& &1.label)
          else
            hosts
            |> Enum.map(fn host ->
              Fields.items(
                host,
                [],
                detail,
                fn -> sources.() ++ [document || prefix] end,
                extensions,
                bindings,
                compiled_names
              )
            end)
            |> common_items()
          end
        else
          []
        end

      :list_or_keys ->
        case List.pop_at(keys, -1) do
          {nil, []} ->
            builtin_option_items(schema, [])

          {{name, _}, parents} ->
            case nested_list_items(nested_default_schema(schema, parents), name, detail) do
              [] -> builtin_option_items(nested_default_schema(schema, keys), [])
              items -> items
            end
        end

      :keys ->
        builtin_option_items(nested_default_schema(schema, keys), detail)

      :value ->
        {name, _spelling} = detail

        types =
          for {key, config} <- nested_default_schema(schema, keys),
              Atom.to_string(key) == name,
              do: config[:type]

        value_items(types)
        |> expand_project_names(prefix, root, sources, compiled_names)

      _ ->
        []
    end
  end

  defp interface_default_key?(schema, keys) do
    {{name, _}, parents} = List.pop_at(keys, -1)

    Enum.any?(nested_default_schema(schema, parents), fn {key, _} ->
      Atom.to_string(key) == name
    end)
  end

  defp nested_default_schema(schema, []), do: schema

  defp nested_default_schema(schema, [{name, _} | rest]) do
    nested =
      Enum.find_value(schema, [], fn {key, config} ->
        if Atom.to_string(key) == name, do: config[:keys]
      end)

    nested_default_schema(nested, rest)
  end

  defp builtin_option_items(schema, used) do
    for {key, definition} <- Enum.sort(schema),
        text = Atom.to_string(key),
        text not in used do
      item(text, 10, text <> ": ", definition[:doc])
    end
  end

  defp nested_list_items(schema, name, list) do
    types =
      for {key, definition} <- schema,
          Atom.to_string(key) == name,
          do: Behaviors.definition_type(definition)

    list_value_items(types, list)
  end

  defp list_value_items(types, {spelling, selected}) do
    selected = MapSet.new(selected, &selected_literal_text/1)

    types
    |> Behaviors.list_binding_types()
    |> value_items()
    |> Enum.filter(fn
      %{insertText: text} ->
        (spelling != :symbol or String.starts_with?(text, ":")) and
          not MapSet.member?(selected, text)

      {:modules, _group} ->
        spelling != :symbol
    end)
    |> Enum.uniq()
  end

  defp selected_literal_text(value) do
    case Literal.argument_value(value) do
      {:reference, parts} -> Literal.text({:symbol, Enum.join(parts, ".")})
      literal -> Literal.text(literal)
    end
  end

  defp value_items(types), do: Enum.flat_map(types, &value_items_for/1)

  defp value_items_for(:ash_type), do: type_items()
  defp value_items_for({:or, types}), do: value_items(types)
  defp value_items_for({:wrap_list, type}), do: value_items_for(type)

  defp value_items_for(type) do
    case module_group(type) do
      nil ->
        for value <- literal_values(type), text = Literal.text(value), text do
          item(text, 12, text)
        end

      group ->
        [{:modules, group}]
    end
  end

  defp module_group({schema, Ash.Resource}) when schema in [:spark, :behaviour], do: :resource
  defp module_group({schema, Ash.Domain}) when schema in [:spark, :behaviour], do: :domain
  defp module_group({:or, [{:struct, Reactor}, {:spark, Reactor.Dsl}]}), do: :reactor
  defp module_group(_), do: nil

  defp literal_values(:timeout), do: [:infinity]
  defp literal_values(:boolean), do: [true, false]
  defp literal_values({:literal, value}), do: [value]
  defp literal_values({kind, values}) when kind in [:in, :one_of] and is_list(values), do: values
  defp literal_values(_), do: []

  def declaration_entities(root, path, project, extensions, bindings) do
    if scope = scope(root) do
      {selected, _available} =
        Declarations.completion_extensions(
          scope,
          extensions,
          [root],
          project,
          bindings,
          :selected
        )

      container = root_container({selected, selected}, scope)
      for %{entity: entity} <- containers(container, dsl_path(path)), do: entity
    else
      []
    end
  end

  defp scope(%{name: "fragment", arguments: [_, "for", name]}), do: Map.get(@scopes, name)
  defp scope(%{name: name}), do: Map.get(@scopes, name)

  defp root_container(_extensions, scope) when scope in [:enum, :new_type],
    do: %{
      schema: Ash.SparkFile.type_option_schema(Atom.to_string(scope)),
      sections: [],
      entities: []
    }

  defp root_container({selected, extensions}, scope) do
    selected_sections = Enum.flat_map(selected, & &1.sections())
    selected_names = MapSet.new(selected_sections, &{&1.name, &1.top_level?})

    other_sections =
      extensions
      |> Enum.reject(&(&1 in selected))
      |> Enum.flat_map(& &1.sections())
      |> Enum.reject(&MapSet.member?(selected_names, {&1.name, &1.top_level?}))

    {top_level, named} = Enum.split_with(selected_sections ++ other_sections, & &1.top_level?)

    schemas = {selected, extensions -- selected}

    sections =
      top_level
      |> Declarations.visible_sections(named)
      |> Enum.map(fn {section, prefix} -> section(section, prefix, schemas) end)

    sections =
      case Declarations.use_option_schema(scope) do
        [] -> sections
        schema -> [%{name: :use_options, schema: schema, sections: [], entities: []} | sections]
      end

    %{
      schema: Enum.flat_map(top_level, & &1.schema),
      active_extensions: selected,
      sections: sections,
      entities: Enum.flat_map(top_level, &section_completion_entities(&1, [&1.name], schemas))
    }
  end

  defp section(section, prefix, schemas) do
    path = prefix ++ [section.name]

    %{
      name: section.name,
      block_only?: true,
      describe: section.describe,
      schema: section.schema,
      sections: Enum.map(section.sections, &section(&1, path, schemas)),
      entities: section_completion_entities(section, path, schemas) ++ imported_entities(path)
    }
  end

  defp section_completion_entities(section, path, {selected, inactive}) do
    active = Declarations.section_entities(section, path, selected)
    active_names = MapSet.new(active, & &1.name)

    discoverable =
      section
      |> Declarations.section_entities(path, inactive)
      |> Enum.reject(&MapSet.member?(active_names, &1.name))

    active ++ discoverable
  end

  defp imported_entities([:attributes]) do
    [
      %{
        name: :timestamps,
        call?: true,
        describe: "Declares the inserted_at and updated_at timestamp attributes.",
        args: [],
        schema: Keyword.delete(Ash.Resource.Attribute.create_timestamp_schema(), :name),
        entities: [],
        recursive_as: nil
      }
    ]
  end

  defp imported_entities(_path), do: []

  defp containers(container, []), do: [container]

  defp containers(container, [node | rest]) do
    recursive =
      Map.get_lazy(container, :recursive_entities, fn ->
        Declarations.recursive_entities(container.entities)
      end)

    matches =
      Enum.filter(container.sections, &(Atom.to_string(&1.name) == node.name)) ++
        for entity <- container.entities, Atom.to_string(entity.name) == node.name do
          {nested, recursive} = Declarations.nested_entities([entity], recursive)

          %{
            schema: entity.schema,
            entity: entity,
            args: entity.args,
            sections: [],
            entities: nested,
            recursive_entities: recursive
          }
        end

    Enum.flat_map(matches, &containers(&1, rest))
  end

  defp container_items(%{block_only?: true}, :options, _node), do: []

  defp container_items(%{args: args} = container, :options, %Parser.Node{} = node) do
    count = Enum.count(node.arguments, fn value -> !match?({:option, _, _}, value) end)

    case Enum.at(args, count) do
      {:optional, arg, _} ->
        argument_items(container, arg) ++ container_items(container, :options, nil)

      {:optional, arg} ->
        argument_items(container, arg) ++ container_items(container, :options, nil)

      :type when node.name == "calculate" ->
        [item("auto", @type_kind, ":auto") | type_items()]

      name when is_atom(name) and not is_nil(name) ->
        argument_items(container, name)

      _ ->
        container_items(container, :options, nil)
    end
  end

  defp container_items(container, mode, _node) do
    options =
      for {name, config} <- container.schema do
        name = Atom.to_string(name)
        ending = if mode == :options, do: ": ", else: " "
        item(name, 10, name <> ending, config[:doc])
      end

    if mode == :body do
      sections =
        for %{name: name} = section <- container.sections do
          name = Atom.to_string(name)

          item(name, 9, name <> " do\n\t$0\nend", Map.get(section, :describe))
          |> Map.put(:insertTextFormat, 2)
        end

      entities =
        for entity <- container.entities do
          name = Atom.to_string(entity.name)

          if Map.get(entity, :call?) do
            call_snippet(name, "$0", entity.describe)
          else
            detail = Enum.join([name | Spark.Dsl.Entity.arg_names(entity)], " ")
            item(name, 3, name <> " ", entity.describe) |> Map.put(:detail, detail)
          end
        end

      sections ++ entities ++ options
    else
      options
    end
  end

  defp argument_items(container, key) when key in [:type, :returns] do
    if container.schema[key][:type] in [Ash.OptionsHelpers.ash_type(), :module],
      do: type_items(),
      else: []
  end

  defp argument_items(container, name) do
    case module_group(container.schema[name][:type]) do
      nil -> []
      group -> [{:modules, group}]
    end
  end

  defp type_items(spelling \\ :bare) do
    {prefix, array} =
      case spelling do
        :bare -> {"", "{:array, ${1::string}}"}
        :symbol -> {":", "{:array, ${1::string}}"}
      end

    [
      item(prefix <> "array", @type_kind, array) |> Map.put(:insertTextFormat, 2)
      | Enum.map(Ash.Type.Registry.short_names(), fn {name, module} ->
          text = type_alias_text(Atom.to_string(name), spelling)

          item(text, @type_kind, type_alias_text(Atom.to_string(name), :symbol))
          |> Map.put(:detail, inspect(module))
        end)
    ]
  end

  defp type_alias_text(name, :bare) do
    if Ash.SparkFile.Identifier.field?(name) and
         name not in ["true", "false", "nil", "do", "end"],
       do: name,
       else: type_alias_text(name, :symbol)
  end

  defp type_alias_text(name, :symbol) do
    ":" <> if(Ash.SparkFile.Identifier.name?(name), do: name, else: Jason.encode!(name))
  end

  defp root_options(:resource, [], :body),
    do: Enum.map(~w(domain storage), &item(&1, 10, &1 <> " "))

  defp root_options(:resource, [%{name: "storage"}], {:block_value, "storage"}),
    do: Enum.map(Ash.SparkFile.storage_names(), &item(&1, 12, &1))

  defp root_options(:resource, [%{name: "domain"}], {:block_value, "domain"}),
    do: [item("nil", 12, "nil"), {:modules, :domain}]

  defp root_options(_, _, _), do: []

  defp item(label, kind, text, documentation \\ nil) do
    suggestion = %{label: label, kind: kind, insertText: text}

    if is_binary(documentation),
      do: Map.put(suggestion, :documentation, documentation),
      else: suggestion
  end
end
