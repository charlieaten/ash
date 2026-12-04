# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Graphql do
  @moduledoc false

  import Ash.SparkFile, only: [error!: 2]
  alias Ash.SparkFile.{Declarations, Parser.Node}

  def resource(node, bindings), do: emit(node, :resource, AshGraphql.Resource, bindings)
  def domain(node, bindings), do: emit(node, :domain, AshGraphql.Domain, bindings)

  defp emit(%Node{arguments: [], children: nodes} = node, scope, extension, bindings)
       when is_list(nodes) do
    node = %{node | children: Enum.map(nodes, &normalize(&1, scope))}
    {extension, Declarations.emit_node(node, bindings)}
  end

  defp emit(node, _scope, _extension, _bindings), do: error!(node, "expected a graphql block")

  defp normalize(%Node{name: "type", arguments: [type]} = node, :resource)
       when is_binary(type),
       do: %{node | arguments: [Macro.underscore(type)]}

  defp normalize(%Node{name: name, children: children} = node, :domain)
       when name in ["queries", "mutations"] and is_list(children),
       do: %{node | children: Enum.map(children, &expand_action_path/1)}

  defp normalize(node, _scope), do: node

  @action_path ~r/\A((?:[A-Z][A-Za-z_0-9]*\.)*[A-Z][A-Za-z_0-9]*)\.([a-z_][A-Za-z_0-9]*[?!]?)\z/

  defp expand_action_path(%Node{arguments: [name, target | options]} = node)
       when is_binary(target) do
    case Regex.run(@action_path, target, capture: :all_but_first) do
      [resource, action] -> %{node | arguments: [resource, name, action | options]}
      nil -> node
    end
  end

  defp expand_action_path(node), do: node
end
