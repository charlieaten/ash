# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Verifiers.ValidateAggregatesSupported do
  @moduledoc """
  Confirms that all aggregates are supported by the data layer
  """
  use Spark.Dsl.Verifier

  alias Spark.Dsl.Entity
  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @impl true
  def verify(dsl_state) do
    resource = Verifier.get_persisted(dsl_state, :module)

    errors =
      for aggregate <- Ash.Resource.Info.aggregates(dsl_state),
          error = support_error(resource, aggregate),
          do: error

    if errors == [], do: :ok, else: {:error, errors}
  end

  defp support_error(resource, %{related?: false} = aggregate),
    do: unrelated_aggregate_error(resource, aggregate)

  defp support_error(resource, aggregate),
    do: relationship_path_error(resource, resource, aggregate, aggregate.relationship_path)

  defp unrelated_aggregate_error(resource, aggregate) do
    name = aggregate.name
    kind = aggregate.kind
    location = Entity.anno(aggregate)
    can_do_aggregate_kind? = Ash.DataLayer.data_layer_can?(resource, {:aggregate, kind})
    can_do_unrelated? = Ash.DataLayer.data_layer_can?(resource, {:aggregate, :unrelated})

    cond do
      not can_do_aggregate_kind? ->
        DslError.exception(
          module: resource,
          location: location,
          message: "data layer does not support #{kind} aggregates",
          path: [:aggregates, name]
        )

      not can_do_unrelated? ->
        DslError.exception(
          module: resource,
          location: location,
          message: "data layer does not support unrelated aggregates",
          path: [:aggregates, name]
        )

      true ->
        nil
    end
  end

  defp relationship_path_error(_resource, _root, _aggregate, []), do: nil

  defp relationship_path_error(resource, root, aggregate, [hop | rest]) do
    relationship = Ash.Resource.Info.relationship(resource, hop)

    cond do
      is_nil(relationship) ->
        invalid_hop(
          root,
          aggregate,
          hop,
          rest,
          "relationship referenced in aggregate `#{inspect(resource)}.#{hop}` does not exist"
        )

      Ash.DataLayer.data_layer_can?(resource, {:aggregate_relationship, relationship}) ->
        relationship_path_error(relationship.destination, root, aggregate, rest)

      true ->
        invalid_hop(
          root,
          aggregate,
          hop,
          rest,
          "`#{inspect(resource)}.#{hop}` is not aggregatable"
        )
    end
  end

  defp invalid_hop(root, aggregate, hop, rest, message) do
    DslError.exception(
      module: root,
      location: Entity.property_anno(aggregate, :relationship_path) || Entity.anno(aggregate),
      message: message,
      path: [
        :aggregates,
        aggregate.name,
        :relationship_path,
        hop,
        length(aggregate.relationship_path) - length(rest) - 1
      ]
    )
  end
end
