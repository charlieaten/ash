# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.ResourceReferences do
  @moduledoc false

  alias Ash.SparkFile.{Declarations, Parser}

  def diagnostics(sections, fragments, known, extensions) do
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

      attribute_names =
        MapSet.new(
          attribute_names(sections) ++
            compiled_names(compiled, &Ash.Resource.Info.attributes/1) ++
            Enum.flat_map(compiled, &relationship_attributes/1)
        )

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

      increment_diagnostics =
        if Enum.any?(sections, &(&1.name == "temporal")) do
          []
        else
          Enum.flat_map(changes, &increment_diagnostics(&1, attribute_names))
        end

      Enum.uniq(action_diagnostics ++ increment_diagnostics)
    else
      _ -> []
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

  defp attribute_names(sections) do
    attributes =
      Enum.flat_map(entries(sections, "attributes"), fn
        %{name: "timestamps"} ->
          ["inserted_at", "updated_at"]

        %{name: declaration, arguments: [{:symbol, name} | _]}
        when declaration in ~w(attribute create_timestamp update_timestamp integer_primary_key uuid_primary_key uuid_v7_primary_key) ->
          [name]

        _ ->
          []
      end)

    generated =
      for %{name: "belongs_to", arguments: [{:symbol, name} | _]} = node <-
            entries(sections, "relationships"),
          option(node, "define_attribute?") not in [false, "false"] do
        case option(node, "source_attribute") do
          {:symbol, source} -> source
          _ -> name <> "_id"
        end
      end

    attributes ++ generated
  end

  defp relationship_attributes(config) do
    for %{type: :belongs_to, define_attribute?: true, source_attribute: name} <-
          Ash.Resource.Info.relationships(config),
        do: Atom.to_string(name)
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
         %{name: "change", arguments: [{:call, "increment", [{:symbol, name} | _]} | _]} = node,
         known
       ) do
    with false <- MapSet.member?(known, name),
         [{{:symbol, ^name}, token} | _] <- symbol_tokens(node) do
      [diagnostic(node, token, "Unknown attribute :#{name} in increment.")]
    else
      _ -> []
    end
  end

  defp increment_diagnostics(_node, _known), do: []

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
