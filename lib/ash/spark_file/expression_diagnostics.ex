# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.ExpressionDiagnostics do
  @moduledoc false

  alias Ash.Error.Query.NoSuchFunction
  alias Ash.SparkFile.Parser
  alias Ash.SparkFile.Parser.Node

  def scope(%Node{name: "resource", children: nodes}, module),
    do: {module, calculation_nodes(nodes)}

  def scope(_node, _module), do: nil

  def check(scopes) do
    for {resource, nodes} <- scopes,
        %Node{arguments: [name | _]} = node <- nodes,
        {:symbol, name} <- [name],
        %{calculation: {Ash.Resource.Calculation.Expression, options}} <-
          [Ash.Resource.Info.calculation(resource, name)],
        {:error, %NoSuchFunction{function: function} = error} <-
          [hydrate(options[:expr], resource)] do
      node
      |> call_location(function)
      |> Map.merge(%{file: node.file, severity: :error, message: Exception.message(error)})
    end
  end

  defp calculation_nodes(nodes) do
    Enum.flat_map(nodes || [], fn
      %Node{name: "dsl", children: children} ->
        calculation_nodes(children)

      %Node{name: "calculations", children: children} ->
        Enum.filter(children || [], &(&1.name == "calculate"))

      _ ->
        []
    end)
  end

  defp hydrate(expression, resource) do
    Ash.Filter.hydrate_refs(expression, %{
      resource: resource,
      data_layer: Ash.DataLayer.data_layer(resource),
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
