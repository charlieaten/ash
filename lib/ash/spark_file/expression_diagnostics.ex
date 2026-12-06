# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.ExpressionDiagnostics do
  @moduledoc false

  alias Ash.Error.Query.NoSuchFunction
  alias Ash.SparkFile.Parser
  alias Ash.SparkFile.Parser.Node

  def scope(%Node{name: "resource", children: nodes}, module, fragments),
    do: {:resource, module, fragments, expression_nodes(nodes)}

  def scope(
        %Node{name: "fragment", arguments: [_, "for", "resource"], children: nodes},
        module,
        _
      ),
      do: {:fragment, module, expression_nodes(nodes)}

  def scope(_node, _module, _fragments), do: nil

  def check(scopes) do
    fragments = for {:fragment, module, nodes} <- scopes, into: %{}, do: {module, nodes}

    for {:resource, resource, attachments, nodes} <- scopes,
        node <- nodes ++ Enum.flat_map(attachments, &Map.get(fragments, &1, [])),
        {node, expression, target, parents} <- expressions(node, resource),
        {:error, %NoSuchFunction{function: function} = error} <-
          [hydrate(expression, target, parents)],
        uniq: true do
      node
      |> call_location(function)
      |> Map.merge(%{file: node.file, severity: :error, message: Exception.message(error)})
    end
  end

  defp expression_nodes(nodes) do
    Enum.flat_map(nodes || [], fn
      %Node{name: "dsl", children: children} ->
        expression_nodes(children)

      %Node{name: "calculations", children: children} ->
        Enum.filter(children || [], &(&1.name == "calculate"))

      %Node{name: "actions", children: children} ->
        Enum.filter(children || [], &(&1.name == "read"))

      %Node{name: "relationships", children: children} ->
        Enum.filter(children || [], &(&1.name in ~w(belongs_to has_one has_many many_to_many)))

      _ ->
        []
    end)
  end

  defp expressions(%Node{name: "calculate", arguments: [{:symbol, name} | _]} = node, resource) do
    case Ash.Resource.Info.calculation(resource, name) do
      %{calculation: {Ash.Resource.Calculation.Expression, options}} ->
        [{node, options[:expr], resource, []}]

      _ ->
        []
    end
  end

  defp expressions(%Node{name: "read", arguments: [{:symbol, name} | _]} = node, resource) do
    case Ash.Resource.Info.action(resource, String.to_existing_atom(name), :read) do
      %{filters: filters} ->
        filter_expressions(node, filters, resource, [])

      _ ->
        []
    end
  end

  defp expressions(%Node{arguments: [{:symbol, name} | _]} = node, resource) do
    case Ash.Resource.Info.relationship(resource, name) do
      %{filters: filters, destination: destination} ->
        filter_expressions(node, filters, destination, [resource])

      _ ->
        []
    end
  end

  defp expressions(_node, _resource), do: []

  defp filter_expressions(node, filters, resource, parents) do
    children = Enum.filter(node.children || [], &(&1.name == "filter"))

    Enum.zip_with(children, filters, fn child, filter ->
      {child, filter.filter, resource, parents}
    end)
  end

  defp hydrate(expression, resource, parents) do
    Ash.Filter.hydrate_refs(expression, %{
      resource: resource,
      data_layer: Ash.DataLayer.data_layer(resource),
      parent_stack: parents,
      eval?: true
    })
  rescue
    # Some expressions need an action-specific template or query context.
    _error -> :unknown
  end

  defp call_location(node, function) do
    name = to_string(function)

    tokens =
      [node | List.wrap(node.children)]
      |> Enum.flat_map(&Map.values(&1.behavior_call_tokens))
      |> Enum.sort_by(&elem(&1, 1))

    case Enum.find(tokens, fn {token, _position} ->
           String.ends_with?("." <> token, "." <> name)
         end) do
      {token, {line, column}} ->
        %{line: line, column: column, end_column: column + Parser.utf16_length(token)}

      nil ->
        Map.take(node, [:line, :column, :end_column])
    end
  end
end
