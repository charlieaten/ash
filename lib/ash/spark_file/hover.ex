# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Hover do
  @moduledoc false

  alias Ash.SparkFile.{Aliases, Declarations, Literal, Parser}

  @modules ~w(resource domain enum new_type typed_struct signals reactor fragment)
  @named ~w(attribute argument field calculate calculation identity pipeline read create update destroy action belongs_to has_one has_many many_to_many)
  @typed ~w(attribute argument field calculate calculation)

  def item(document, label, sources \\ fn -> [] end)

  def item({source, cursor_end, _cursor}, label, sources),
    do: item({source, cursor_end}, label, sources)

  def item({source, cursor_end}, label, sources)
      when is_integer(cursor_end) and cursor_end > 0 and cursor_end <= byte_size(source) do
    lines = source |> binary_part(0, cursor_end) |> String.split(~r/\r\n|\n|\r/)
    position = {length(lines), Parser.utf16_length(List.last(lines))}

    nodes = Parser.project_declarations([source])
    project = fn -> Parser.project_declarations(sources.()) ++ nodes end
    Enum.find_value(nodes, &find(&1, &1, position, label, project))
  end

  def item(_document, _label, _sources), do: nil

  defp find(node, root, position, label, project) do
    declaration(node, position, label) ||
      pipeline_reference(node, root, position, label, project) ||
      Enum.find_value(List.wrap(node.children), &find(&1, root, position, label, project))
  end

  defp declaration(
         %{name: kind, arguments: [name | rest], argument_tokens: [token | _]} = node,
         position,
         label
       )
       when kind in @modules or kind in @named do
    if at_token?(token, position, label) do
      detail =
        case {kind, name} do
          {kind, module} when kind in @modules and is_binary(module) ->
            if Parser.module_name?(module), do: "#{kind} #{module}"

          {kind, {:symbol, _} = symbol} when kind in @named ->
            suffix = if kind in @typed, do: type_suffix(List.first(rest)), else: ""
            "#{kind} #{Literal.text(symbol)}#{suffix}"

          _ ->
            nil
        end

      if detail, do: suggestion(node, label, detail)
    end
  end

  defp declaration(_node, _position, _label), do: nil

  defp pipeline_reference(
         %{name: "pipe_through"} = node,
         root,
         position,
         ":" <> name = label,
         project
       ) do
    if Enum.any?(node.expression_reference_tokens, &at_token?(&1, position, label)) do
      case selected_pipeline(root, name, project) do
        %Parser.Node{} = pipeline ->
          suggestion(pipeline, label, "pipeline #{label}")

        %Ash.Resource.Pipeline{description: description} ->
          hover_item(label, "pipeline #{label}", description)

        nil ->
          nil
      end
    end
  end

  defp pipeline_reference(_node, _root, _position, _label, _project), do: nil

  defp selected_pipeline(root, name, project) do
    case Parser.resource_fragments(root) do
      [] ->
        find_pipeline(pipeline_nodes(root), name)

      fragments ->
        known =
          for %{name: "fragment", arguments: [module, "for", scope]} = node <- project.(),
              into: %{},
              do: {fragment_name(module), {scope, node}}

        lookup = fn name -> fragment_source(name, known) end

        fragments
        |> Enum.map(&fragment_name/1)
        |> Declarations.fragment_order(fn module ->
          case lookup.(module) do
            {:source, node} ->
              Enum.map(Parser.resource_fragments(node), &fragment_name/1)

            {:compiled, atom} ->
              Enum.map(
                Declarations.loaded_fragment_attachments(atom, Ash.Resource),
                &fragment_name/1
              )

            nil ->
              []
          end
        end)
        |> Enum.reverse()
        |> Enum.reduce_while(find_pipeline(pipeline_nodes(root), name), fn module, local ->
          case lookup.(module) do
            {:source, node} ->
              continue_pipeline_lookup(find_pipeline(pipeline_nodes(node), name), local)

            {:compiled, atom} ->
              continue_pipeline_lookup(
                find_pipeline(Ash.Resource.Info.pipelines(atom.spark_dsl_config()), name),
                local
              )

            nil ->
              {:halt, nil}
          end
        end)
    end
  end

  defp continue_pipeline_lookup(nil, local), do: {:cont, local}
  defp continue_pipeline_lookup(pipeline, _local), do: {:halt, pipeline}

  defp find_pipeline(pipelines, name) do
    pipelines
    |> Enum.reverse()
    |> Enum.find(fn
      %{name: "pipeline", arguments: [{:symbol, ^name} | _]} -> true
      %Ash.Resource.Pipeline{name: atom} -> Atom.to_string(atom) == name
      _ -> false
    end)
  end

  defp fragment_source(name, known) do
    case Map.fetch(known, name) do
      {:ok, {"resource", node}} ->
        {:source, node}

      :error ->
        with module when not is_nil(module) <- Aliases.compiled_module(name),
             true <- Declarations.loaded_fragment?(module, Ash.Resource),
             true <- function_exported?(module, :spark_dsl_config, 0) do
          {:compiled, module}
        else
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp fragment_name(name) when is_atom(name), do: name |> Atom.to_string() |> fragment_name()
  defp fragment_name("Elixir." <> name), do: name
  defp fragment_name(name), do: name

  defp pipeline_nodes(root) do
    root.children
    |> List.wrap()
    |> Enum.flat_map(fn
      %{name: "dsl"} = node -> pipeline_nodes(node)
      %{name: "pipelines", children: children} -> List.wrap(children)
      _ -> []
    end)
  end

  defp at_token?({label, {line, column}}, {line, end_column}, label),
    do: column + Parser.utf16_length(label) == end_column

  defp at_token?(_token, _position, _label), do: false

  defp suggestion(node, label, detail), do: hover_item(label, detail, description(node))

  defp hover_item(label, detail, doc) do
    item = %{label: label, detail: detail, insertText: label}
    if is_binary(doc), do: Map.put(item, :documentation, doc), else: item
  end

  defp description(node) do
    Enum.find_value(node.arguments, fn
      {:option, key, {:string, text}}
      when key in ["description", {:symbol, "description"}, {:string, "description"}] ->
        text

      _ ->
        nil
    end) ||
      Enum.find_value(List.wrap(node.children), fn
        %{name: "description", arguments: [{:string, text}]} -> text
        %{name: name} = child when name in ["dsl", "resource", "domain"] -> description(child)
        _ -> nil
      end)
  end

  defp type_suffix({:tuple, [array, item]}) when array in ["array", {:symbol, "array"}],
    do: ", {:array#{type_suffix(item)}}"

  defp type_suffix(type) when is_binary(type) do
    if Parser.module_name?(type), do: ", #{type}", else: ""
  end

  defp type_suffix({:symbol, _} = type), do: ", #{Literal.text(type)}"
  defp type_suffix(_type), do: ""
end
