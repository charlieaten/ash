# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Verifiers.ValidateActionReferences do
  @moduledoc "Validates action selections and upsert references."
  use Spark.Dsl.Verifier

  alias Ash.Resource.Info
  alias Spark.Dsl.{Entity, Verifier}
  alias Spark.Error.DslError

  @impl true
  def verify(dsl) do
    module = Verifier.get_persisted(dsl, :module)
    attributes = MapSet.new(Info.attributes(dsl), & &1.name)
    identities = MapSet.new(Info.identities(dsl), & &1.name)

    errors =
      Enum.flat_map(Info.actions(dsl), fn action ->
        selected = Map.get(action, :action_select)

        field_errors(module, action, :action_select, selected, attributes) ++
          upsert_errors(module, action, attributes, identities)
      end)

    if errors == [], do: :ok, else: {:error, errors}
  end

  defp upsert_errors(module, %{type: :create} = action, attributes, identities) do
    identity = action.upsert_identity

    identity_errors =
      if is_nil(identity) || MapSet.member?(identities, identity) do
        []
      else
        [
          invalid_reference(
            module,
            action,
            :upsert_identity,
            [identity],
            "No identity #{inspect(identity)} exists for the upsert on action #{inspect(action.name)}."
          )
        ]
      end

    identity_errors ++
      field_errors(module, action, :upsert_fields, action.upsert_fields, attributes)
  end

  defp upsert_errors(_module, _action, _attributes, _identities), do: []

  defp field_errors(_module, _action, _option, fields, _attributes)
       when fields in [nil, :replace_all],
       do: []

  defp field_errors(module, action, option, fields, attributes) do
    {prefix, fields} =
      case fields do
        {mode, fields} when mode in [:replace, :replace_all_except] -> {[mode], fields}
        fields -> {[], fields}
      end

    for field <- Enum.uniq(List.wrap(fields)), field not in attributes do
      invalid_reference(
        module,
        action,
        option,
        prefix ++ [field],
        "#{option} requires an attribute. No attribute #{inspect(field)} exists for action #{inspect(action.name)}."
      )
    end
  end

  defp invalid_reference(module, action, option, reference, message) do
    DslError.exception(
      module: module,
      location: Entity.property_anno(action, option) || Entity.anno(action),
      path: [:actions, action.name, option | reference],
      message: message
    )
  end
end
