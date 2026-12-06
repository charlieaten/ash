# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Verifiers.VerifyIdentityFields do
  @moduledoc """
  Raises an error on potentially incompatible identity attributes.
  """
  use Spark.Dsl.Verifier

  alias Ash.Resource.Info
  alias Spark.Dsl.{Entity, Verifier}
  alias Spark.Error.DslError

  @impl true
  def verify(dsl) do
    module = Verifier.get_persisted(dsl, :module)

    errors =
      for identity <- Info.identities(dsl),
          {key, index} <- Enum.with_index(identity.keys),
          !(Info.attribute(dsl, key) || Info.calculation(dsl, key)) do
        DslError.exception(
          module: module,
          location: Entity.property_anno(identity, :keys) || Entity.anno(identity),
          message: "All identity keys must be attributes or calculations. Got: #{inspect(key)}",
          path: [:identities, identity.name, :keys, key, index]
        )
      end

    if errors == [], do: :ok, else: {:error, errors}
  end
end
