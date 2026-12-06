# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Transformers.DefaultAccept do
  @moduledoc "Sets the default `accept` for each action"

  use Spark.Dsl.Transformer

  alias Ash.Resource.Info
  alias Spark.Dsl.{Entity, Extension, Transformer}
  alias Spark.Error.DslError

  def transform(dsl_state) do
    public_attribute_names =
      dsl_state
      |> Transformer.get_entities([:attributes])
      |> Enum.filter(&(&1.public? && &1.writable?))
      |> Enum.map(& &1.name)

    default_default_accept =
      if Ash.Resource.Info.embedded?(dsl_state) do
        :*
      else
        []
      end

    default_accept =
      Transformer.get_option(
        dsl_state,
        [:actions],
        :default_accept
      ) || default_default_accept

    dsl_state =
      Transformer.set_option(dsl_state, [:actions], :default_accept, default_accept)

    dsl_state
    |> Transformer.get_entities([:actions])
    |> Enum.reject(&(&1.type == :action))
    |> Enum.reduce({:ok, dsl_state}, fn
      %{type: :read}, {:ok, _dsl_state} = acc ->
        acc

      %{type: :destroy, soft?: false} = action, {:ok, dsl_state} ->
        new_dsl_state =
          Transformer.replace_entity(
            dsl_state,
            [:actions],
            %{action | accept: []},
            &(&1.name == action.name && &1.type == action.type)
          )

        {:ok, new_dsl_state}

      action, {:ok, dsl_state} ->
        dsl_state =
          if is_nil(action.accept) do
            Transformer.persist(dsl_state, {:accept_source, action.name}, :default_accept)
          else
            dsl_state
          end

        accept =
          List.wrap(action.accept || default_accept)
          |> Enum.flat_map(fn
            :* -> public_attribute_names
            attribute_name -> [attribute_name]
          end)

        argument_names = Enum.map(action.arguments, & &1.name)

        case Enum.reject(accept, &Info.attribute(dsl_state, &1)) do
          [] ->
            :ok

          [field | _] ->
            raise accept_error(
                    dsl_state,
                    action,
                    field,
                    "Cannot accept #{inspect([field])}, because they are not attributes."
                  )
        end

        case Enum.reject(Map.get(action, :require_attributes, []), &(&1 in accept)) do
          [] ->
            :ok

          [field | _] ->
            raise field_error(
                    dsl_state,
                    action,
                    :require_attributes,
                    field,
                    "Cannot require #{inspect([field])}, because they are not accepted. You must accept in addition to requiring."
                  )
        end

        for field <- Map.get(action, :allow_nil_input, []), field not in accept do
          error =
            field_error(
              dsl_state,
              action,
              :allow_nil_input,
              field,
              "It is not necessary to allow nil inputs that are not accepted, got: #{inspect([field])}"
            )

          Spark.Warning.warn(Exception.message(error), error.location)
        end

        accept =
          Enum.reject(accept, &(&1 in argument_names))

        new_dsl_state =
          Transformer.replace_entity(
            dsl_state,
            [:actions],
            %{action | accept: accept},
            &(&1.name == action.name && &1.type == action.type)
          )

        {:ok, new_dsl_state}
    end)
  end

  @doc false
  def accept_error(dsl_state, action, field, message) do
    case Transformer.get_persisted(dsl_state, {:accept_source, action.name}) do
      nil ->
        field_error(dsl_state, action, :accept, field, message)

      option ->
        DslError.exception(
          module: Transformer.get_persisted(dsl_state, :module),
          location: Extension.get_opt_anno(dsl_state, [:actions], option) || Entity.anno(action),
          path: [:actions, action.name, option, field],
          message: message
        )
    end
  end

  defp field_error(dsl_state, action, option, field, message) do
    DslError.exception(
      module: Transformer.get_persisted(dsl_state, :module),
      location: Entity.property_anno(action, option) || Entity.anno(action),
      path: [:actions, action.name, option, field],
      message: message
    )
  end

  def after?(Ash.Resource.Transformers.BelongsToAttribute), do: true
  def after?(Ash.Resource.Transformers.CreateJoinRelationship), do: true
  def after?(Ash.Resource.Transformers.SetPrimaryActions), do: true
  def after?(_), do: false
end
