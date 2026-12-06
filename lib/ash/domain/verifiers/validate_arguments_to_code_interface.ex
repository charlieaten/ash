# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Domain.Verifiers.ValidateArgumentsToCodeInterface do
  @moduledoc """
  Validate the arguments defined in the code interface
  and reject arguments that are not action attributes/arguments,
  or, for calculation interfaces, not calculation arguments or resource fields
  """
  use Spark.Dsl.Verifier

  alias Ash.Resource.Verifiers.ValidateArgumentsToCodeInterface

  @impl true
  def verify(dsl) do
    module = Spark.Dsl.Verifier.get_persisted(dsl, :module)

    errors =
      Enum.flat_map(Ash.Domain.Info.resource_references(dsl), &reference_errors(&1, module))

    if errors == [], do: :ok, else: {:error, errors}
  end

  defp reference_errors(reference, module) do
    resource = reference.resource
    attributes = Ash.Resource.Info.attributes(resource)

    Enum.flat_map(reference.definitions, fn
      %Ash.Resource.Interface{} = interface ->
        action = Ash.Resource.Info.action(resource, interface.action || interface.name)

        ValidateArgumentsToCodeInterface.action_errors(interface, action, attributes, module) ++
          ValidateArgumentsToCodeInterface.lookup_errors(interface, action, resource, module)

      %Ash.Resource.CalculationInterface{} = interface ->
        ValidateArgumentsToCodeInterface.calculation_errors(interface, resource, module)

      _ ->
        []
    end)
  end
end
