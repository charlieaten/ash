# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Verifiers.ValidateTemporalKeys do
  @moduledoc """
  Verifies `temporal_keys` on relationships involving temporal resources.

  When either side of a `has_one`/`has_many`/`belongs_to` is temporal, the
  relationship must declare `temporal_keys` matching each side's period attribute
  (`nil` for a non-temporal side).

  This runs as a verifier (not a transformer) so it can inspect the destination
  resource's temporality without introducing a compile-time dependency.
  """
  use Spark.Dsl.Verifier

  alias Spark.Dsl.{Entity, Verifier}
  alias Spark.Error.DslError

  @types [:has_one, :has_many, :belongs_to]

  @impl true
  def verify(dsl_state) do
    module = Verifier.get_persisted(dsl_state, :module)
    source_temporal? = Ash.Resource.Info.temporal?(dsl_state)
    source_attribute = Ash.Resource.Info.temporal_attribute(dsl_state)

    errors =
      for relationship <- Verifier.get_entities(dsl_state, [:relationships]),
          relationship.type in @types,
          error <- validate(relationship, module, source_temporal?, source_attribute) do
        error
      end

    if errors == [], do: :ok, else: {:error, errors}
  end

  defp validate(relationship, module, source_temporal?, source_attribute) do
    if Code.ensure_loaded?(relationship.destination) do
      dest_temporal? = Ash.Resource.Info.temporal?(relationship.destination)
      dest_attribute = Ash.Resource.Info.temporal_attribute(relationship.destination)

      if not source_temporal? and not dest_temporal? do
        []
      else
        expected =
          {if(source_temporal?, do: source_attribute), if(dest_temporal?, do: dest_attribute)}

        check(relationship, module, expected)
      end
    else
      []
    end
  end

  defp check(%{temporal_keys: nil} = relationship, module, expected) do
    [error(module, relationship, expected, [])]
  end

  defp check(relationship, module, expected) do
    Enum.flat_map([0, 1], fn index ->
      if elem(relationship.temporal_keys, index) == elem(expected, index),
        do: [],
        else: [error(module, relationship, expected, [:temporal_keys, index])]
    end)
  end

  defp error(module, relationship, expected, path_suffix) do
    DslError.exception(
      module: module,
      path: [:relationships, relationship.name | path_suffix],
      location: Entity.property_anno(relationship, :temporal_keys) || Entity.anno(relationship),
      message:
        "Relationship `#{relationship.name}` involves a temporal resource and must set " <>
          "`temporal_keys #{inspect(expected)}` (got #{inspect(relationship.temporal_keys)})"
    )
  end
end
