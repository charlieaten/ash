# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.ResourceReferences do
  @moduledoc false

  alias Ash.Resource.{Change, Info}
  alias Ash.SparkFile.{Declarations, ExpressionDiagnostics, Parser, Pipelines, Types}
  alias Spark.Dsl.Entity

  @attribute_changes %{
    "atomic_set" => Change.AtomicSet,
    "atomic_update" => Change.Atomic,
    "increment" => Change.Increment,
    "optimistic_lock" => Change.OptimisticLock,
    "prevent_change" => Change.PreventChange,
    "set_attribute" => Change.SetAttribute,
    "set_new_attribute" => Change.SetAttribute,
    "update_change" => Change.UpdateChange
  }

  @relationship_changes %{
    "cascade_destroy" => {Change.CascadeDestroy, :destroy},
    "cascade_update" => {Change.CascadeUpdate, :update},
    "relate_actor" => {Change.RelateActor, nil}
  }

  @managed_action_options ~w(on_no_match on_match on_missing on_lookup)

  @arithmetic_changes ["increment", "optimistic_lock"]

  @non_arithmetic_types [
    Ash.Type.Atom,
    Ash.Type.Binary,
    Ash.Type.Boolean,
    Ash.Type.CiString,
    Ash.Type.Date,
    Ash.Type.DateTime,
    Ash.Type.File,
    Ash.Type.Function,
    Ash.Type.Keyword,
    Ash.Type.Map,
    Ash.Type.Module,
    Ash.Type.NaiveDatetime,
    Ash.Type.String,
    Ash.Type.Struct,
    Ash.Type.Time,
    Ash.Type.TimeUsec,
    Ash.Type.Tuple,
    Ash.Type.UUID,
    Ash.Type.UUIDv7,
    Ash.Type.Union,
    Ash.Type.UrlEncodedBinary,
    Ash.Type.UtcDatetime,
    Ash.Type.UtcDatetimeUsec
  ]

  def diagnostics(
        sections,
        fragments,
        known,
        extensions,
        types,
        data_layer,
        {resource, attachment_source}
      ) do
    inherited = Enum.map(fragments, &fragment_inventory(&1, known))

    duplicate_pipelines =
      duplicate_pipeline_warnings(
        entries(sections, "pipelines") ++ Enum.flat_map(inherited, &inherited_pipelines/1),
        attachment_source
      )

    # An extension transformer can add declarations that aren't visible in source.
    # In that case defer to the native compiler's view of the resource.
    with true <- Enum.all?(extensions, &source_inventory?/1),
         false <- :unknown in inherited do
      fragment_sections = for {:source, sections} <- inherited, section <- sections, do: section

      compiled =
        inherited
        |> Enum.reverse()
        |> Enum.flat_map(fn
          {:compiled, _, config} -> [config]
          _ -> []
        end)

      all_sections = sections ++ fragment_sections
      pipelines = entries(all_sections, "pipelines")

      pipeline_names =
        for %{name: "pipeline", arguments: [{:symbol, name} | _]} <- pipelines, do: name

      pipeline_names =
        MapSet.new(pipeline_names ++ compiled_names(compiled, &Ash.Resource.Info.pipelines/1))

      attributes = attribute_types(all_sections, compiled)

      action_diagnostics =
        pipeline_diagnostics(entries(sections, "actions"), pipeline_names, nil) ++
          pipeline_diagnostics(entries(fragment_sections, "actions"), pipeline_names, resource)

      changes =
        entries(all_sections, "changes") ++
          Enum.flat_map(pipelines ++ entries(all_sections, "actions"), &List.wrap(&1.children))

      # Core temporal transforms may add attributes missing from the source inventory.
      complete_attributes? =
        data_layer != :embedded &&
          !Enum.any?(all_sections, &(&1.name == "temporal")) &&
          !Enum.any?(compiled, &Ash.Resource.Info.temporal?/1)

      change_diagnostics =
        Enum.flat_map(
          changes,
          &attribute_change_diagnostics(&1, attributes, types, complete_attributes?)
        )

      Enum.uniq(duplicate_pipelines ++ action_diagnostics ++ change_diagnostics)
    else
      _ -> duplicate_pipelines
    end
  end

  def compiled_diagnostics(locations, generated_file) do
    entries = Map.new(Enum.flat_map(locations, & &1.entries), &{&1.first, &1})

    for %{expression_scope: {:resource, resource, _, _}} <- locations,
        %Change{change: {module, options}} = change <- resource_changes(resource),
        annotation = Entity.property_anno(change, :change) || Entity.anno(change),
        source = ExpressionDiagnostics.expression_source(annotation, entries, generated_file),
        target = source.change_target,
        {token, message} <- compiled_change_errors(resource, module, options, target),
        uniq: true,
        do: diagnostic(source, token, message)
  end

  def publication_diagnostics(locations, generated_file) do
    entries = Map.new(Enum.flat_map(locations, & &1.entries), &{&1.first, &1})

    for %{expression_scope: {:resource, resource, _, _}} <- locations,
        publication <- Ash.Notifier.PubSub.Info.publications(resource),
        property <- [:topic, :except],
        annotation = Entity.property_anno(publication, property) || Entity.anno(publication),
        source = ExpressionDiagnostics.expression_source(annotation, entries, generated_file),
        {name, token} <-
          publication_references(
            Map.get(publication, property),
            source.publication_tokens[property]
          ),
        message = publication_warning(property, resource, publication.type, name),
        uniq: true do
      %{diagnostic(source, token, message) | severity: :warning}
    end
  end

  defp publication_warning(:topic, resource, _type, name) do
    if name not in [nil, :_pkey, :_tenant] and is_nil(Info.field(resource, name)) and
         not Map.has_key?(resource.__struct__(), name) do
      "Unknown PubSub topic field #{inspect(name)} on #{inspect(resource)}."
    end
  end

  defp publication_warning(:except, resource, type, name) do
    case Info.action(resource, name) do
      nil ->
        "Unknown PubSub exclusion #{inspect(name)} on #{inspect(resource)}."

      %{type: ^type} ->
        nil

      %{type: actual} ->
        "PubSub exclusion #{inspect(name)} refers to a #{actual} action. This publication matches #{type} actions."
    end
  end

  defp publication_references(values, locations) when is_list(values) do
    values
    |> Enum.with_index()
    |> Enum.flat_map(fn {value, index} ->
      location = if is_map(locations), do: Map.get(locations, index), else: locations
      publication_references(value, location)
    end)
  end

  defp publication_references(name, {_, _} = token) when is_atom(name), do: [{name, token}]
  defp publication_references(_value, _location), do: []

  defp compiled_change_errors(
         resource,
         module,
         options,
         %{helper: helper, argument: token} = target
       ) do
    cond do
      @attribute_changes[helper] == module ->
        key = if module == Change.PreventChange, do: :field, else: :attribute

        with name when is_atom(name) and not is_nil(name) <- options[key],
             message when is_binary(message) <-
               compiled_attribute_change_error(resource, helper, name) do
          [{token, message}]
        else
          _ -> []
        end

      helper == "manage_relationship" and module == Change.ManageRelationship ->
        managed_action_errors(resource, options, target)

      match?({^module, _}, @relationship_changes[helper]) ->
        {_, action_type} = @relationship_changes[helper]
        relationship_change_errors(resource, options, target, action_type)

      true ->
        []
    end
  end

  defp managed_action_errors(resource, options, target) do
    with %{type: type, destination: destination} = relationship <-
           Info.relationship(resource, options[:relationship]),
         false <- is_list(Map.get(relationship, :through)) do
      for {key, tuple} <- options[:opts] || [],
          is_tuple(tuple) and tuple_size(tuple) > 1,
          [operation | arguments] = Tuple.to_list(tuple),
          is_atom(operation),
          {name, index} <- Enum.with_index(arguments),
          is_atom(name) and not is_nil(name),
          {scope, kind} <-
            List.wrap(
              managed_action_slot(
                Atom.to_string(key),
                Atom.to_string(operation),
                Atom.to_string(type),
                index,
                length(arguments)
              )
            ),
          related = if(scope == :join, do: Map.get(relationship, :through), else: destination),
          not is_nil(related) and Info.resource?(related),
          not match?(%{type: ^kind}, Info.action(related, name)),
          token when not is_nil(token) <- [target.options[{Atom.to_string(key), index}]] do
        {token, "manage_relationship: no #{kind} action #{inspect(name)} on #{inspect(related)}."}
      end
    else
      _ -> []
    end
  end

  def managed_action_slot("on_no_match", "create", _type, 0, _arity), do: {:destination, :create}

  def managed_action_slot("on_no_match", "create", "many_to_many", 1, _arity),
    do: {:join, :create}

  def managed_action_slot("on_match", "update", _type, 0, _arity), do: {:destination, :update}
  def managed_action_slot("on_match", "update", "many_to_many", 1, _arity), do: {:join, :update}

  def managed_action_slot("on_match", "update_join", "many_to_many", 0, _arity),
    do: {:join, :update}

  def managed_action_slot("on_match", "destroy", "many_to_many", 0, arity) when arity <= 1 do
    if Application.get_env(:ash, :many_to_many_destroy_destination_on_match?, false),
      do: {:destination, :destroy},
      else: {:join, :destroy}
  end

  def managed_action_slot(key, "destroy", _type, 0, _arity) when key in ~w(on_match on_missing),
    do: {:destination, :destroy}

  def managed_action_slot(key, "destroy", "many_to_many", 1, _arity)
      when key in ~w(on_match on_missing),
      do: {:join, :destroy}

  def managed_action_slot(key, "unrelate", type, 0, _arity) when key in ~w(on_match on_missing) do
    case type do
      "many_to_many" -> {:join, :destroy}
      type when type in ~w(has_many has_one) -> {:destination, :update}
      _ -> nil
    end
  end

  def managed_action_slot("on_lookup", operation, type, 0, _arity)
      when operation in ~w(relate relate_and_update) do
    case type do
      "many_to_many" -> {:join, :create}
      type when type in ~w(has_many has_one) -> {:destination, :update}
      _ -> nil
    end
  end

  def managed_action_slot("on_lookup", operation, _type, 1, _arity)
      when operation in ~w(relate relate_and_update),
      do: {:destination, :read}

  def managed_action_slot(_key, _operation, _type, _index, _arity), do: nil

  defp relationship_change_errors(resource, options, target, action_type) do
    name = options[:relationship]

    case Info.relationship(resource, name) do
      nil ->
        [{target.argument, "Unknown relationship #{inspect(name)} in #{target.helper}."}]

      %{type: type}
      when target.helper == "relate_actor" and type not in [:belongs_to, :has_one] ->
        [
          {target.argument,
           "relate_actor requires a belongs_to or has_one relationship, got #{type}."}
        ]

      %{destination: destination} when not is_nil(action_type) ->
        cascade_action_errors(destination, options, target, action_type)

      _ ->
        []
    end
  end

  defp cascade_action_errors(destination, options, target, action_type) do
    if Info.resource?(destination) do
      action =
        if options[:action] do
          cascade_action_error(destination, options[:action], action_type, :action, target)
        else
          if !Info.primary_action(destination, action_type) do
            {target.argument,
             "#{target.helper}: #{inspect(destination)} has no primary #{action_type} action."}
          end
        end

      read = cascade_action_error(destination, options[:read_action], :read, :read_action, target)
      Enum.reject([action, read], &is_nil/1)
    else
      []
    end
  end

  defp cascade_action_error(_destination, nil, _type, _key, _target), do: nil

  defp cascade_action_error(destination, name, expected, key, target) do
    if !match?(%{type: ^expected}, Info.action(destination, name)) do
      token = Map.get(target.options, key, target.argument)

      {token,
       "#{target.helper}: no #{expected} action #{inspect(name)} on #{inspect(destination)}."}
    end
  end

  defp resource_changes(resource) do
    Info.changes(resource) ++
      Enum.flat_map(
        Info.pipelines(resource) ++ Info.actions(resource),
        &Map.get(&1, :changes, [])
      )
  end

  defp compiled_attribute_change_error(resource, helper, name) do
    case Info.attribute(resource, name) do
      nil ->
        unknown_attribute_error(helper, Atom.to_string(name))

      %{type: type} ->
        if helper in @arithmetic_changes and unsupported_arithmetic_type?(compiled_subtype(type)) do
          declared_type =
            Enum.find_value(Ash.Type.Registry.builtin_short_names(), type, fn {name, module} ->
              if type == module, do: name
            end)

          arithmetic_type_error(helper, Atom.to_string(name), declared_type)
        end
    end
  end

  defp compiled_subtype({:array, _} = type), do: type
  defp compiled_subtype(type), do: Ash.Type.NewType.subtype_of(type)

  defp source_inventory?(extension) when extension in [Ash.Resource.Dsl, Ash.Policy.Authorizer],
    do: true

  defp source_inventory?(extension) do
    extension.transformers() == [] && extension.dsl_patches() == []
  end

  defp fragment_inventory(module, known) do
    case Map.fetch(known, module) do
      {:ok, %{scope: :resource, node: %{children: children}}} ->
        {:source, unwrap_sections(children)}

      :error ->
        if Declarations.loaded_fragment?(module, Ash.Resource) &&
             function_exported?(module, :spark_dsl_config, 0) do
          {:compiled, module, module.spark_dsl_config()}
        else
          :unknown
        end

      _ ->
        :unknown
    end
  end

  defp inherited_pipelines({:source, sections}), do: entries(sections, "pipelines")

  defp inherited_pipelines({:compiled, module, config}) do
    for %{name: name} <- Info.pipelines(config), do: {:compiled, module, Atom.to_string(name)}
  end

  defp inherited_pipelines(:unknown), do: []

  defp unwrap_sections(nodes) do
    Enum.flat_map(nodes || [], fn
      %{name: "dsl", children: children} -> unwrap_sections(children)
      node -> [node]
    end)
  end

  defp entries(sections, section) do
    Enum.flat_map(sections, fn
      %{name: ^section, children: children} -> children || []
      _ -> []
    end)
  end

  defp compiled_names(configs, entities) do
    Enum.flat_map(configs, fn config -> Enum.map(entities.(config), &Atom.to_string(&1.name)) end)
  end

  defp attribute_types(sections, compiled) do
    schemas =
      Ash.Resource.Dsl.sections()
      |> Enum.find(&(&1.name == :attributes))
      |> Map.fetch!(:entities)
      |> Map.new(&{Atom.to_string(&1.name), &1})

    attributes =
      Enum.flat_map(entries(sections, "attributes"), fn
        %{name: "timestamps"} = node ->
          type = option(node, "type") || :utc_datetime_usec
          [{"inserted_at", type}, {"updated_at", type}]

        %{name: declaration, arguments: [{:symbol, name} | _]} = node ->
          case Map.fetch(schemas, declaration) do
            {:ok, schema} -> [{name, Types.declaration_type(node, schema)}]
            :error -> []
          end

        _ ->
          []
      end)

    generated =
      for %{name: "belongs_to", arguments: [{:symbol, name} | _]} = node <-
            entries(sections, "relationships"),
          option(node, "define_attribute?") not in [false, "false"] do
        source =
          case option(node, "source_attribute") do
            {:symbol, source} -> source
            _ -> name <> "_id"
          end

        {source, option(node, "attribute_type")}
      end

    compiled_attributes =
      for config <- compiled, attribute <- Ash.Resource.Info.attributes(config) do
        {Atom.to_string(attribute.name), attribute.type}
      end

    Map.new(
      Enum.flat_map(compiled, &relationship_attributes/1) ++
        generated ++
        compiled_attributes ++ attributes
    )
  end

  defp relationship_attributes(config) do
    for %{type: :belongs_to, define_attribute?: true, source_attribute: name} = relationship <-
          Ash.Resource.Info.relationships(config),
        do: {Atom.to_string(name), relationship.attribute_type}
  end

  defp option(node, key) do
    Enum.find_value(node.children || [], fn
      %{name: ^key, arguments: [value]} -> {value}
      _ -> nil
    end)
    |> case do
      {value} ->
        value

      nil ->
        Enum.find_value(node.arguments, fn
          {:option, ^key, value} -> value
          _ -> nil
        end)
    end
  end

  def local_pipeline_warnings(sections),
    do: duplicate_pipeline_warnings(entries(sections, "pipelines"), fn _module -> nil end)

  defp duplicate_pipeline_warnings(entries, attachment_source) do
    {warnings, _seen} =
      Enum.flat_map_reduce(entries, MapSet.new(), fn
        %{name: "pipeline", arguments: [{:symbol, name} | _], argument_tokens: [token | _]} = node,
        seen ->
          warnings =
            if MapSet.member?(seen, name),
              do: [duplicate_pipeline_warning(node, token, name)],
              else: []

          {warnings, MapSet.put(seen, name)}

        {:compiled, module, name}, seen ->
          warnings =
            if MapSet.member?(seen, name) do
              case attachment_source.(module) do
                %{line: line, column: column, end_column: last} = node ->
                  [duplicate_pipeline_warning(node, {line, column, last}, name, module)]

                nil ->
                  []
              end
            else
              []
            end

          {warnings, MapSet.put(seen, name)}

        _node, seen ->
          {[], seen}
      end)

    Enum.uniq(warnings)
  end

  defp duplicate_pipeline_warning(node, token, name, module \\ nil) do
    origin = if module, do: " from `#{inspect(module)}`", else: ""

    message =
      "Duplicate pipeline `:#{name}`#{origin}. `pipe_through :#{name}` uses the last declaration."

    %{diagnostic(node, token, message) | severity: :warning}
  end

  defp pipeline_diagnostics(actions, known, resource) do
    for %{arguments: [{:symbol, action} | _], children: children} <- actions,
        node <- List.wrap(children),
        {name, token} <- Pipelines.invocation_tokens(node),
        not MapSet.member?(known, name) do
      host = if resource, do: " on resource `#{inspect(resource)}`", else: ""

      message =
        "Action `#{action}` references pipeline `#{name}` via `pipe_through`, but no pipeline named `#{name}` exists#{host}."

      diagnostic(node, token, message)
    end
  end

  def change_target(%{arguments: [{:call, name, [_ | _]} | _]} = node) do
    helper =
      name
      |> String.replace_prefix("Elixir.", "")
      |> String.replace_prefix("Ash.Resource.Change.Builtins.", "")

    if Map.has_key?(@attribute_changes, helper) or Map.has_key?(@relationship_changes, helper) or
         helper == "manage_relationship" do
      if token = Map.get(node.behavior_call_tokens, [{:argument, 0}, 0]) do
        options =
          for key <- [:action, :read_action],
              position =
                Map.get(node.behavior_call_tokens, [{:argument_value, Atom.to_string(key)}, 0]),
              into: %{},
              do: {key, position}

        options =
          if helper == "manage_relationship" do
            Map.filter(node.managed_relationship_tokens, fn
              {{key, _index}, _token} -> key in @managed_action_options
              _ -> false
            end)
          else
            options
          end

        %{helper: helper, argument: token, options: options}
      end
    end
  end

  def change_target(_node), do: nil

  defp attribute_change_diagnostics(
         %{name: "change", arguments: [{:call, _, [{:symbol, field} | _]} | _]} = node,
         attributes,
         types,
         complete?
       ) do
    with %{helper: helper, argument: token} <- change_target(node),
         true <- Map.has_key?(@attribute_changes, helper),
         message when is_binary(message) <-
           source_attribute_change_error(helper, field, attributes, types, complete?) do
      [diagnostic(node, token, message)]
    else
      _ -> []
    end
  end

  defp attribute_change_diagnostics(_node, _attributes, _types, _complete?), do: []

  defp source_attribute_change_error(helper, name, attributes, types, complete?) do
    case Map.fetch(attributes, name) do
      :error ->
        if complete?, do: unknown_attribute_error(helper, name)

      {:ok, reference} ->
        if helper in @arithmetic_changes and
             unsupported_arithmetic_type?(Types.resolve(reference, types)) do
          arithmetic_type_error(helper, name, reference)
        end
    end
  end

  defp unknown_attribute_error(helper, name), do: "Unknown attribute :#{name} in #{helper}."

  defp arithmetic_type_error(helper, name, type),
    do: "#{helper} cannot add to attribute :#{name} of type #{type_name(type)}."

  def arithmetic_attribute?(type, catalog),
    do: not unsupported_arithmetic_type?(Types.resolve(type, catalog))

  defp unsupported_arithmetic_type?({:new_type, subtype}),
    do: unsupported_arithmetic_type?(subtype)

  defp unsupported_arithmetic_type?({:array, _type}), do: true
  defp unsupported_arithmetic_type?(type), do: type in @non_arithmetic_types

  defp type_name({:symbol, name}), do: ":" <> name
  defp type_name({:tuple, [_, element]}), do: "{:array, " <> type_name(element) <> "}"
  defp type_name(type) when is_binary(type), do: type
  defp type_name(type), do: inspect(type)

  defp diagnostic(node, {token, {line, column}}, message),
    do: diagnostic(node, {line, column, column + Parser.utf16_length(token)}, message)

  defp diagnostic(node, {line, column, end_column}, message) do
    %{
      file: node.file,
      line: line,
      column: column,
      end_column: end_column,
      severity: :error,
      message: message
    }
  end
end
