# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Graphql do
  @moduledoc false

  alias Ash.SparkFile.Parser.Node

  def extension(:resource), do: AshGraphql.Resource
  def extension(:domain), do: AshGraphql.Domain
  def extension(_), do: nil

  def normalize_sections(sections, scope, extensions) do
    if extension(scope) in extensions do
      Enum.map(sections, fn
        %Node{name: "graphql"} = node -> normalize_section(node, scope)
        node -> node
      end)
    else
      sections
    end
  end

  defp normalize_section(%Node{children: nodes} = node, scope),
    do: %{node | children: Enum.map(nodes, &normalize(&1, scope))}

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
