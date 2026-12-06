# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Verifiers.ValidateAccept do
  @moduledoc "Validates that accept and reject lists only contain valid attributes"
  use Spark.Dsl.Verifier

  alias Ash.Resource.Info
  alias Ash.Resource.Transformers.DefaultAccept

  @impl true
  def verify(dsl_state) do
    attributes = Map.new(Info.attributes(dsl_state), &{&1.name, &1})

    errors =
      for %{accept: fields} = action <- Info.actions(dsl_state),
          field <- fields,
          error = accept_error(Map.get(attributes, field), dsl_state, action, field) do
        error
      end

    if errors == [], do: :ok, else: {:error, Enum.uniq(errors)}
  end

  defp accept_error(nil, dsl_state, action, field) do
    DefaultAccept.accept_error(
      dsl_state,
      action,
      field,
      "Cannot accept `#{inspect([field])}` because they are not attributes"
    )
  end

  defp accept_error(%{writable?: false}, dsl_state, action, field) do
    DefaultAccept.accept_error(
      dsl_state,
      action,
      field,
      "Cannot accept `#{inspect([field])}` because they are not writable"
    )
  end

  defp accept_error(_attribute, _dsl_state, _action, _field), do: nil
end
