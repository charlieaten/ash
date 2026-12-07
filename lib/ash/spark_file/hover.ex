# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Hover do
  @moduledoc false

  alias Ash.SparkFile.{Literal, Parser, Pipelines}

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
    if Enum.any?(Pipelines.invocation_tokens(node), fn {_, token} ->
         at_token?(token, position, label)
       end) do
      project =
        if root.name == "resource" && Parser.resource_fragments(root) == [],
          do: [],
          else: project.()

      references = Pipelines.references(root, name, project)

      case Enum.uniq_by(references, &elem(&1, 1)) do
        [{_, %Parser.Node{} = pipeline}] ->
          suggestion(pipeline, label, "pipeline #{label}")

        [{_, %Ash.Resource.Pipeline{description: description}}] ->
          hover_item(label, "pipeline #{label}", description)

        _ ->
          if Enum.any?(references, fn {_, pipeline} -> is_struct(pipeline) end) do
            doc =
              Enum.map_join(references, "\n\n", fn {host, pipeline} ->
                "**#{host}**\n\n#{pipeline_description(pipeline)}"
              end)

            hover_item(label, "pipeline #{label}", doc)
          end
      end
    end
  end

  defp pipeline_reference(_node, _root, _position, _label, _project), do: nil

  defp pipeline_description(%Parser.Node{} = node),
    do: description(node) || "No description provided."

  defp pipeline_description(%Ash.Resource.Pipeline{description: description}),
    do: description || "No description provided."

  defp pipeline_description(:unknown), do: "Pipeline could not be resolved."
  defp pipeline_description(nil), do: "No pipeline declaration in this resource."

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
