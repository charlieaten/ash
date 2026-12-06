# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Notifier.PubSub.Verifiers.VerifyActionNames do
  @moduledoc "Verifies action names in configured publications"
  use Spark.Dsl.Verifier

  alias Spark.Dsl.Entity

  def verify(dsl) do
    module =
      Spark.Dsl.Verifier.get_persisted(dsl, :module)

    errors =
      for publication <- Ash.Notifier.PubSub.Info.publications(dsl),
          not is_nil(publication.action),
          message =
            action_error(
              Ash.Resource.Info.action(dsl, publication.action),
              module,
              publication.action
            ) do
        Spark.Error.DslError.exception(
          path: [:pub_sub, :publish, :action, publication.action],
          location: Entity.property_anno(publication, :action) || Entity.anno(publication),
          module: module,
          message: message
        )
      end

    if errors == [], do: :ok, else: {:error, errors}
  end

  defp action_error(nil, module, action) do
    "Non-existent action #{inspect(module)}.#{action} referenced in `pub_sub` notifier."
  end

  defp action_error(%{type: :action}, module, action) do
    """
    Invalid action #{inspect(module)}.#{action} referenced in `pub_sub` notifier.

    Only create, update and destroy actions emit notifications, not generic actions.
    """
  end

  defp action_error(_action, _module, _name), do: nil
end
