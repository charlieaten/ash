# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.ResourceSyntax do
  @moduledoc false

  alias Ash.SparkFile.Parser.Node

  @short_types ~w(uuid string integer boolean atom)
  @relationship_options %{
    "required" => {:option, "allow_nil?", "false"},
    "primary_key" => {:option, "primary_key?", "true"}
  }

  def normalize(%Node{name: "attributes", children: children} = node) when is_list(children),
    do: %{node | children: Enum.map(children, &attribute/1)}

  def normalize(%Node{name: "relationships", children: children} = node)
      when is_list(children),
      do: %{node | children: Enum.map(children, &relationship/1)}

  def normalize(%Node{name: "actions", children: children} = node) when is_list(children),
    do: %{node | children: Enum.map(children, &action/1)}

  def normalize(node), do: node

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

  defp relationship(node), do: node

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
