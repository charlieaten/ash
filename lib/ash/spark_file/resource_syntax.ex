# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.ResourceSyntax do
  @moduledoc false

  alias Ash.SparkFile.Parser.Node

  @short_types ~w(uuid string integer boolean atom)
  @aggregates ~w(count first max min sum avg exists custom list)
  @relationship_options %{
    "required" => {:option, "allow_nil?", "false"},
    "primary_key" => {:option, "primary_key?", "true"}
  }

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

  def normalize(%Node{name: "relationships", children: children} = node, _)
      when is_list(children),
      do: %{node | children: Enum.map(children, &relationship/1)}

  def normalize(%Node{name: "actions", children: children} = node, _) when is_list(children),
    do: %{node | children: Enum.map(children, &action/1)}

  def normalize(%Node{name: "aggregates", children: children} = node, _) when is_list(children),
    do: %{node | children: Enum.map(children, &aggregate/1)}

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

  defp relationship(%Node{name: "belongs_to", arguments: [name, target | flags]} = node) do
    {flags, options} = Enum.split_while(flags, &is_map_key(@relationship_options, &1))
    options = Enum.map(flags, &Map.fetch!(@relationship_options, &1)) ++ options
    %{node | arguments: [name, target | options]}
  end

  defp relationship(%Node{name: kind, arguments: arguments, children: children} = node)
       when kind in ["has_one", "has_many"] do
    arguments =
      Enum.map(arguments, fn
        {:option, "through", value} -> {:option, "through", relationship_path(value)}
        argument -> argument
      end)

    children =
      if is_list(children) do
        Enum.map(children, fn
          %Node{name: "through", arguments: [value]} = option ->
            %{option | arguments: [relationship_path(value)]}

          option ->
            option
        end)
      end

    %{node | arguments: arguments, children: children}
  end

  defp relationship(node), do: node

  defp aggregate(%Node{name: kind, arguments: [name, path | options]} = node)
       when kind in @aggregates do
    children = if is_list(node.children), do: Enum.map(node.children, &join_filter/1)
    %{node | arguments: [name, relationship_path(path) | options], children: children}
  end

  defp aggregate(node), do: node

  defp join_filter(%Node{name: "join_filter", arguments: [path | options]} = node),
    do: %{node | arguments: [relationship_path(path) | options]}

  defp join_filter(node), do: node

  defp relationship_path(path) when is_binary(path) do
    case String.split(path, ".") do
      [_first, _second | _] = parts ->
        if Enum.all?(parts, &Ash.SparkFile.Identifier.field?/1), do: parts, else: path

      [_single] ->
        path
    end
  end

  defp relationship_path(path), do: path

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

  defp action(
         %Node{name: "create", arguments: [name, "accepts", fields], children: children} = node
       )
       when is_list(fields) do
    accept = %{node | name: "accept", arguments: [fields], children: nil}
    %{node | arguments: [name], children: [accept | Enum.map(children || [], &action_option/1)]}
  end

  defp action(node), do: node

  defp action_option(%Node{name: "primary", arguments: [], children: nil} = node),
    do: %{node | name: "primary?", arguments: ["true"]}

  defp action_option(node), do: node
end
