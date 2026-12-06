# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Notifier.PubSub.Verifiers.VerifyCalcTransforms do
  @moduledoc "Verifies that atom transforms reference valid calculations and derives `returns` from them."
  use Spark.Dsl.Verifier

  alias Spark.Dsl.Entity

  def verify(dsl) do
    module = Spark.Dsl.Verifier.get_persisted(dsl, :module)

    errors =
      for publication <- Ash.Notifier.PubSub.Info.publications(dsl),
          is_atom(publication.transform) and not is_nil(publication.transform),
          name = publication.transform,
          message = calculation_error(Ash.Resource.Info.calculation(dsl, name), module, name) do
        Spark.Error.DslError.exception(
          path: [:pub_sub, :publish, :transform, name],
          location: Entity.property_anno(publication, :transform) || Entity.anno(publication),
          module: module,
          message: message
        )
      end

    if errors == [], do: :ok, else: {:error, errors}
  end

  defp calculation_error(nil, module, name) do
    "Publication references calculation `#{name}` as transform, " <>
      "but no such calculation exists on `#{inspect(module)}`."
  end

  defp calculation_error(%{type: :auto}, _module, name) do
    "Publication references calculation `#{name}` as transform, " <>
      "but that calculation has type `:auto` which could not be resolved. " <>
      "Please set an explicit type on the calculation."
  end

  defp calculation_error(_calculation, _module, _name), do: nil
end
