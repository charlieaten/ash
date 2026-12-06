# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Verifiers.ValidateManagedRelationshipOpts do
  @moduledoc """
  Verifies managed relationship arguments, relationships, and options.
  """
  use Spark.Dsl.Verifier

  alias Ash.Changeset.ManagedRelationshipHelpers
  alias Spark.Dsl.Entity
  alias Spark.Dsl.Verifier

  @impl true
  def verify(dsl_state) do
    relationships = Verifier.get_entities(dsl_state, [:relationships])

    dsl_state
    |> Verifier.get_entities([:actions])
    |> Enum.reject(&(&1.type in [:read, :action]))
    |> Enum.each(fn action ->
      action.changes
      |> Enum.filter(
        &match?(%Ash.Resource.Change{change: {Ash.Resource.Change.ManageRelationship, _}}, &1)
      )
      |> Enum.each(&verify_change!(&1, action, relationships, dsl_state))
    end)

    :ok
  end

  defp verify_change!(
         %Ash.Resource.Change{change: {_, opts}} = change,
         action,
         relationships,
         dsl_state
       ) do
    location = Entity.property_anno(change, :change) || Entity.anno(change) || Entity.anno(action)

    error_options = [
      module: Verifier.get_persisted(dsl_state, :module),
      path: [:actions, action.type, action.name, :change, :manage_relationship],
      location: location
    ]

    if !Enum.find(action.arguments, &(&1.name == opts[:argument])) do
      raise_error!(
        error_options,
        [:argument],
        "Action #{action.name} has no argument `#{inspect(opts[:argument])}`."
      )
    end

    relationship =
      Enum.find(relationships, &(&1.name == opts[:relationship])) ||
        raise_error!(
          error_options,
          [:relationship],
          "No such relationship #{opts[:relationship]} exists."
        )

    if is_list(Map.get(relationship, :through)) do
      raise_error!(error_options, [:relationship], """
      Cannot use manage_relationship on #{opts[:relationship]}, because it has a through path.
      Relationships with through paths are read-only.
      """)
    end

    if ensure_compiled?(relationship) do
      validate_options!(relationship, opts[:opts], error_options)
    end
  end

  defp validate_options!(relationship, opts, error_options) do
    schema = Ash.Changeset.manage_relationship_schema()

    type_options =
      Spark.Options.validate!(Keyword.take(opts, [:type]), Keyword.take(schema, [:type]))

    schema =
      if type_options[:type] do
        Enum.reduce(Ash.Changeset.manage_relationship_opts(type_options[:type]), schema, fn {key,
                                                                                             value},
                                                                                            schema ->
          Spark.Options.Helpers.set_default!(schema, key, value)
        end)
      else
        schema
      end

    ManagedRelationshipHelpers.sanitize_opts(relationship, Spark.Options.validate!(opts, schema))
  rescue
    error in Spark.Options.ValidationError ->
      case List.first(error.keys_path) || List.first(List.wrap(error.key)) do
        key when is_atom(key) and not is_nil(key) ->
          raise_error!(error_options, [:option, key], Exception.message(error))

        _ ->
          raise_error!(error_options, [], Exception.message(error))
      end

    error ->
      reraise Spark.Error.DslError,
              Keyword.put(error_options, :message, """
              The following error was raised when validating options provided to manage_relationship.

              #{Exception.format(:error, error, __STACKTRACE__)}
              """),
              __STACKTRACE__
  end

  defp raise_error!(options, path, message) do
    raise Spark.Error.DslError,
          options |> Keyword.update!(:path, &(&1 ++ path)) |> Keyword.put(:message, message)
  end

  defp ensure_compiled?(%Ash.Resource.Relationships.ManyToMany{
         through: through,
         destination: destination
       }) do
    Code.ensure_loaded?(through) && Code.ensure_loaded?(destination)
  end

  defp ensure_compiled?(%{destination: destination}) do
    Code.ensure_loaded?(destination)
  end
end
