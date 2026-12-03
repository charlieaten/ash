# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Graphql do
  @moduledoc false

  import Ash.SparkFile, only: [block: 3, call: 2, error!: 2, module!: 2, name!: 2]
  alias Ash.SparkFile.Parser.Node

  def resource(node), do: emit(node, :resource, AshGraphql.Resource)
  def domain(node), do: emit(node, :domain, AshGraphql.Domain)

  defp emit(%Node{arguments: [], children: nodes}, scope, extension) when is_list(nodes) do
    {extension, block(:graphql, [], Enum.map(nodes, &declaration!(&1, scope)))}
  end

  defp emit(node, _scope, _extension), do: error!(node, "expected a graphql block")

  defp declaration!(%Node{name: "type", arguments: [type], children: nil} = node, :resource)
       when is_binary(type),
       do: call(:type, [name!(node, Macro.underscore(type))])

  defp declaration!(%Node{name: "queries", arguments: [], children: nodes}, scope)
       when is_list(nodes),
       do: block(:queries, [], Enum.map(nodes, &query!(&1, scope)))

  defp declaration!(node, _scope), do: error!(node, "invalid GraphQL declaration")

  defp query!(%Node{name: "list", arguments: [name, action], children: nil} = node, :resource) do
    call(:list, [name!(node, name), name!(node, action)])
  end

  defp query!(%Node{name: "list", arguments: [name, action], children: nil} = node, :domain)
       when is_binary(action) do
    case String.split(action, ".") |> Enum.split(-1) do
      {[_ | _] = resource, [action]} ->
        call(:list, [
          module!(node, Enum.join(resource, ".")),
          name!(node, name),
          name!(node, action)
        ])

      _ ->
        error!(node, "expected a domain query action in the form Resource.action")
    end
  end

  defp query!(node, _scope), do: error!(node, "invalid GraphQL query")
end
