# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.ResourceSyntax do
  @moduledoc false

  alias Ash.SparkFile.{Parser, Parser.Node}

  @legacy_attribute_types ~w(uuid string integer boolean atom)

  def normalize(%Node{name: "calculations", children: children} = node)
      when is_list(children),
      do: %{node | children: Enum.map(children, &calculation/1)}

  def normalize(node), do: node

  def reject_attribute_shorthand!(%Node{name: "timestamps", call_opener: nil} = node) do
    Parser.error!(
      node.file,
      {node.line, node.column, node.end_column},
      "write the 'timestamps' helper call with parentheses"
    )
  end

  def reject_attribute_shorthand!(%Node{children: nil, name: name} = node)
      when name != "timestamps" do
    replacement =
      case node.arguments do
        ["uuid", "primary_key"] ->
          "uuid_primary_key :#{name}"

        [type] when type in @legacy_attribute_types ->
          "attribute :#{name}, :#{type}, public?: true"

        [type, "required"] when type in @legacy_attribute_types ->
          "attribute :#{name}, :#{type}, public?: true, allow_nil?: false"

        _ ->
          nil
      end

    if replacement do
      Parser.error!(
        node.file,
        {node.line, node.column, node.end_column},
        "write an explicit Ash attribute declaration: #{replacement}"
      )
    end
  end

  def reject_attribute_shorthand!(_node), do: :ok

  defp calculation(%Node{name: "calculate", arguments: arguments, children: children} = node) do
    arguments =
      arguments
      |> List.update_at(2, &expression_calculation/1)
      |> Enum.map(&calculation_option/1)

    children = if is_list(children), do: Enum.map(children, &calculation_option/1)
    %{node | arguments: arguments, children: children}
  end

  defp calculation(node), do: node

  defp calculation_option({:option, "calculation", value}),
    do: {:option, "calculation", expression_calculation(value)}

  defp calculation_option(%Node{name: "calculation", arguments: [value]} = node),
    do: %{node | arguments: [expression_calculation(value)]}

  defp calculation_option(option), do: option

  # Spark's behaviour option accepts atoms and {atom, list} as implementations.
  # An explicit expr() may evaluate to either shape.
  defp expression_calculation({:call, "expr", [_]} = expression),
    do: {:tuple, ["Ash.Resource.Calculation.Expression", [{:option, "expr", expression}]]}

  defp expression_calculation(value), do: value
end
