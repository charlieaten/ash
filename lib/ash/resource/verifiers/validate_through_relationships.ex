# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Verifiers.ValidateThroughRelationships do
  @moduledoc """
  Validates the relationship references, destination, and cycle constraints of
  each `through` path.
  """
  use Spark.Dsl.Verifier

  alias Ash.Resource.Relationships.Through
  alias Spark.Dsl.Entity
  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @impl true
  def verify(dsl) do
    module = Verifier.get_persisted(dsl, :module)

    through_relationships =
      dsl
      |> Ash.Resource.Info.relationships()
      |> Enum.filter(&is_non_empty_list(&1))

    errors =
      case through_relationships do
        [] ->
          []

        [first | _] ->
          if Ash.DataLayer.data_layer_can?(dsl, :through_relationship) do
            Enum.flat_map(through_relationships, fn relationship ->
              List.wrap(
                through_error(relationship.source, relationship.through, relationship, module) ||
                  cycle_error(relationship, module)
              )
            end)
          else
            [
              DslError.exception(
                module: module,
                location: through_annotation(first),
                path: [:relationships, first.name, :through],
                message: """
                The data layer for `#{inspect(module)}` does not support `through` relationships.

                Through relationships require data layer support. If you are using `ash_postgres`,
                make sure you have a version that includes through relationship support.
                """
              )
            ]
          end
      end

    if errors == [], do: :ok, else: {:error, errors}
  end

  defp through_error(resource, [step | rest], relationship, module) do
    case Ash.Resource.Info.relationship(resource, step) do
      nil ->
        DslError.exception(
          module: module,
          location: through_annotation(relationship),
          path: [:relationships, relationship.name, :through, step],
          message:
            "Relationship `#{relationship.name}` has through path #{inspect(relationship.through)}, but relationship `#{step}` does not exist on #{inspect(resource)}"
        )

      %{destination: destination} when rest == [] and destination != relationship.destination ->
        DslError.exception(
          module: module,
          location: Entity.property_anno(relationship, :destination) || Entity.anno(relationship),
          path: [:relationships, relationship.name, :destination, relationship.destination],
          message:
            "Relationship `#{relationship.name}` has through path #{inspect(relationship.through)} which resolves to #{inspect(destination)}, but the declared destination is #{inspect(relationship.destination)}"
        )

      _step when rest == [] ->
        nil

      %{destination: destination} ->
        through_error(destination, rest, relationship, module)
    end
  end

  defp cycle_error(relationship, module) do
    case Through.find_cycle(
           relationship.source,
           relationship.name,
           relationship.through,
           &Ash.Resource.Info.relationship/2
         ) do
      {chain, step, index} ->
        DslError.exception(
          module: module,
          location: through_annotation(relationship),
          path: [:relationships, relationship.name, :through, step, index],
          message: Through.cycle_message(chain)
        )

      nil ->
        nil
    end
  end

  defp through_annotation(relationship),
    do: Entity.property_anno(relationship, :through) || Entity.anno(relationship)

  defp is_non_empty_list(%{through: through}) when is_list(through), do: through != []
  defp is_non_empty_list(_relationship), do: false
end
