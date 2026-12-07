# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Hover do
  @moduledoc false

  alias Ash.SparkFile.{Literal, Parser}

  @modules ~w(resource domain enum new_type typed_struct signals reactor fragment)
  @named ~w(attribute argument field calculate calculation identity pipeline read create update destroy action belongs_to has_one has_many many_to_many)
  @typed ~w(attribute argument field calculate calculation)

  def item({source, cursor_end}, label)
      when is_integer(cursor_end) and cursor_end > 0 and cursor_end <= byte_size(source) do
    lines = source |> binary_part(0, cursor_end) |> String.split(~r/\r\n|\n|\r/)
    position = {length(lines), Parser.utf16_length(List.last(lines))}

    source
    |> then(&Parser.project_declarations([&1]))
    |> Enum.find_value(&find(&1, &1, position, label))
  end

  def item(_document, _label), do: nil

  defp find(node, root, position, label) do
    declaration(node, position, label) ||
      pipeline_reference(node, root, position, label) ||
      Enum.find_value(List.wrap(node.children), &find(&1, root, position, label))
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

  defp pipeline_reference(%{name: "pipe_through"} = node, root, position, ":" <> name = label) do
    if Enum.any?(node.expression_reference_tokens, &at_token?(&1, position, label)) do
      root
      |> pipeline_nodes()
      |> Enum.reverse()
      |> Enum.find_value(fn
        %{name: "pipeline", arguments: [{:symbol, ^name} | _]} = target ->
          suggestion(target, label, "pipeline #{label}")

        _ ->
          nil
      end)
    end
  end

  defp pipeline_reference(_node, _root, _position, _label), do: nil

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

  defp suggestion(node, label, detail) do
    item = %{label: label, detail: detail, insertText: label}
    if doc = description(node), do: Map.put(item, :documentation, doc), else: item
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
