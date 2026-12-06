# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.ResourceReferences do
  @moduledoc false

  alias Ash.Resource.{Change, Info}
  alias Ash.SparkFile.{Declarations, ExpressionDiagnostics, Parser, Types}
  alias Spark.Dsl.Entity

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

  def diagnostics(sections, fragments, known, extensions, types) do
    # An extension transformer can add declarations that aren't visible in source.
    # In that case defer to the native compiler's view of the resource.
    with true <- Enum.all?(extensions, &source_inventory?/1),
         {fragment_sections, compiled} <- fragment_declarations(fragments, known) do
      sections = sections ++ fragment_sections
      pipelines = entries(sections, "pipelines")

      pipeline_names =
        for %{name: "pipeline", arguments: [{:symbol, name} | _]} <- pipelines, do: name

      pipeline_names =
        MapSet.new(pipeline_names ++ compiled_names(compiled, &Ash.Resource.Info.pipelines/1))

      attributes = attribute_types(sections, compiled)

      action_diagnostics =
        for %{arguments: [{:symbol, action} | _], children: children} <-
              entries(sections, "actions"),
            %{name: "pipe_through", arguments: [names | _]} = node <- children || [],
            diagnostic <- pipeline_diagnostics(node, action, names, pipeline_names) do
          diagnostic
        end

      changes =
        entries(sections, "changes") ++
          Enum.flat_map(pipelines ++ entries(sections, "actions"), &List.wrap(&1.children))

      # Core temporal transforms may add attributes missing from the source inventory.
      complete_attributes? =
        !Enum.any?(sections, &(&1.name == "temporal")) &&
          !Enum.any?(compiled, &Ash.Resource.Info.temporal?/1)

      increment_diagnostics =
        Enum.flat_map(
          changes,
          &increment_diagnostics(&1, attributes, types, complete_attributes?)
        )

      Enum.uniq(action_diagnostics ++ increment_diagnostics)
    else
      _ -> []
    end
  end

  def compiled_diagnostics(locations, generated_file) do
    entries = Map.new(Enum.flat_map(locations, & &1.entries), &{&1.first, &1})

    for %{expression_scope: {:resource, resource, _, _}} <- locations,
        %Change{change: {Change.Increment, options}} = change <- resource_changes(resource),
        name when is_atom(name) and not is_nil(name) <- [options[:attribute]],
        annotation = Entity.property_anno(change, :change) || Entity.anno(change),
        source = ExpressionDiagnostics.expression_source(annotation, entries, generated_file),
        not is_nil(source),
        [{{:symbol, spelling}, token} | _] <- [symbol_tokens(source)],
        spelling == Atom.to_string(name),
        message = compiled_increment_error(resource, name),
        uniq: true,
        do: diagnostic(source, token, message)
  end

  defp resource_changes(resource) do
    Info.changes(resource) ++
      Enum.flat_map(
        Info.pipelines(resource) ++ Info.actions(resource),
        &Map.get(&1, :changes, [])
      )
  end

  defp compiled_increment_error(resource, name) do
    case Info.attribute(resource, name) do
      nil ->
        "Unknown attribute #{inspect(name)} in increment."

      %{type: type} ->
        if unsupported_increment_type?(Ash.Type.NewType.subtype_of(type)) do
          declared_type =
            Enum.find_value(Ash.Type.Registry.builtin_short_names(), type, fn {name, module} ->
              if type == module, do: name
            end)

          increment_type_error(Atom.to_string(name), declared_type)
        end
    end
  end

  defp source_inventory?(extension) when extension in [Ash.Resource.Dsl, Ash.Policy.Authorizer],
    do: true

  defp source_inventory?(extension) do
    extension.transformers() == [] && extension.dsl_patches() == []
  end

  defp fragment_declarations(fragments, known) do
    Enum.reduce_while(fragments, {[], []}, fn module, {source, compiled} ->
      case Map.fetch(known, module) do
        {:ok, %{scope: :resource, node: %{children: children}}} ->
          {:cont, {source ++ unwrap_sections(children), compiled}}

        :error ->
          if Declarations.loaded_fragment?(module, Ash.Resource) &&
               function_exported?(module, :spark_dsl_config, 0) do
            {:cont, {source, [module.spark_dsl_config() | compiled]}}
          else
            {:halt, :unknown}
          end

        _ ->
          {:halt, :unknown}
      end
    end)
  end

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
        %{name: "timestamps"} ->
          [{"inserted_at", :utc_datetime_usec}, {"updated_at", :utc_datetime_usec}]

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

  defp pipeline_diagnostics(node, action, names, known) do
    names = List.wrap(names)

    names
    |> Enum.zip(symbol_tokens(node))
    |> Enum.flat_map(fn
      {{:symbol, name}, {{:symbol, name}, token}} ->
        if MapSet.member?(known, name) do
          []
        else
          message =
            "Action `#{action}` references pipeline `#{name}` via `pipe_through`, but no pipeline named `#{name}` exists."

          [diagnostic(node, token, message)]
        end

      _ ->
        []
    end)
  end

  defp increment_diagnostics(
         %{name: "change", arguments: [{:call, helper, [{:symbol, name} | _]} | _]} = node,
         attributes,
         types,
         complete?
       )
       when helper in ["increment", "Ash.Resource.Change.Builtins.increment"] do
    with [{{:symbol, ^name}, token} | _] <- symbol_tokens(node),
         message when is_binary(message) <- increment_error(name, attributes, types, complete?) do
      [diagnostic(node, token, message)]
    else
      _ -> []
    end
  end

  defp increment_diagnostics(_node, _attributes, _types, _complete?), do: []

  defp increment_error(name, attributes, types, complete?) do
    case Map.fetch(attributes, name) do
      :error ->
        if complete?, do: "Unknown attribute :#{name} in increment."

      {:ok, reference} ->
        if unsupported_increment_type?(Types.resolve(reference, types)) do
          increment_type_error(name, reference)
        end
    end
  end

  defp increment_type_error(name, type),
    do: "increment cannot add to attribute :#{name} of type #{type_name(type)}."

  defp unsupported_increment_type?({:new_type, subtype}), do: unsupported_increment_type?(subtype)
  defp unsupported_increment_type?({:array, _type}), do: true
  defp unsupported_increment_type?(type), do: type in @non_arithmetic_types

  defp type_name({:symbol, name}), do: ":" <> name
  defp type_name({:tuple, [_, element]}), do: "{:array, " <> type_name(element) <> "}"
  defp type_name(type) when is_binary(type), do: type
  defp type_name(type), do: inspect(type)

  defp symbol_tokens(node) do
    for {":" <> _ = text, position} = token <- node.expression_reference_tokens do
      {Parser.symbol!(text, node.file, position), token}
    end
  end

  defp diagnostic(node, {token, {line, column}}, message) do
    %{
      file: node.file,
      line: line,
      column: column,
      end_column: column + Parser.utf16_length(token),
      severity: :error,
      message: message
    }
  end
end
