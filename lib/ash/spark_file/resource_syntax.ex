# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.ResourceSyntax do
  @moduledoc false

  alias Ash.SparkFile.Parser.Node

  @short_types ~w(uuid string integer boolean atom)
  def normalize(%Node{name: "attributes", children: children} = node, attribute_names)
      when is_list(children) do
    %{
      node
      | children:
          Enum.map(children, fn child ->
            if MapSet.member?(attribute_names, child.name), do: child, else: attribute(child)
          end)
    }
  end

  def normalize(%Node{name: "calculations", children: children} = node, _) when is_list(children),
    do: %{node | children: Enum.map(children, &calculation/1)}

  def normalize(node, _attribute_names), do: node

  defp attribute(%Node{name: name, arguments: ["uuid", "primary_key"], children: nil} = node),
    do: %{node | name: "uuid_primary_key", arguments: [name]}

  defp attribute(%Node{name: name, arguments: [type | flags], children: nil} = node)
       when type in @short_types and flags in [[], ["required"]] do
    options = [{:option, "public?", "true"}]
    options = if flags == [], do: options, else: options ++ [{:option, "allow_nil?", "false"}]
    %{node | name: "attribute", arguments: [name, type | options]}
  end

  defp attribute(node), do: node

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
