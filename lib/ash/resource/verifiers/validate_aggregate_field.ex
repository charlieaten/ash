# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Verifiers.ValidateAggregateField do
  @moduledoc """
  Validates field, read action, and join filter references in resource aggregates.
  """
  use Spark.Dsl.Verifier

  alias Ash.Error.Invalid.NoSuchAction
  alias Ash.Error.Query.NoReadAction
  alias Ash.Query.Aggregate
  alias Ash.Resource.Info
  alias Spark.Dsl.{Entity, Verifier}
  alias Spark.Error.DslError

  @impl true
  def verify(dsl) do
    module = Verifier.get_persisted(dsl, :module)

    errors =
      Enum.flat_map(Info.aggregates(dsl), fn aggregate ->
        destination =
          if aggregate.related?,
            do: Info.related(dsl, aggregate.relationship_path),
            else: aggregate.resource

        destination_errors(aggregate, destination, module) ++
          join_filter_errors(aggregate, module)
      end)

    if errors == [], do: :ok, else: {:error, errors}
  end

  defp destination_errors(%{related?: false} = aggregate, destination, module) do
    case Aggregate.validate_unrelated_target(destination) do
      :ok ->
        destination_field_errors(aggregate, destination, module)

      {:error, error} ->
        [
          invalid_reference(
            module,
            aggregate,
            :relationship_path,
            destination,
            "Aggregate #{inspect(aggregate.name)}: #{Exception.message(error)}"
          )
        ]
    end
  end

  defp destination_errors(aggregate, destination, module),
    do: destination_field_errors(aggregate, destination, module)

  defp destination_field_errors(aggregate, destination, module) do
    if Info.resource?(destination) do
      List.wrap(field_error(aggregate, destination, module)) ++
        read_action_errors(aggregate, destination, module)
    else
      []
    end
  end

  defp field_error(%{field: field} = aggregate, destination, module) when not is_nil(field) do
    if !(Info.attribute(destination, field) || Info.calculation(destination, field) ||
           Info.aggregate(destination, field)) do
      invalid_reference(
        module,
        aggregate,
        :field,
        field,
        "Aggregate field must be an attribute, calculation, or aggregate. Got: #{inspect(field)} on #{inspect(destination)}"
      )
    end
  end

  defp field_error(_aggregate, _destination, _module), do: nil

  defp read_action_errors(aggregate, destination, module) do
    result =
      Aggregate.read_action_for(
        module,
        aggregate.relationship_path,
        destination,
        aggregate.read_action
      )

    message =
      case result do
        {:ok, %{name: action, arguments: arguments}, supplied} ->
          supplied = Map.new(supplied)

          required =
            for arg <- arguments,
                not arg.allow_nil? and is_nil(arg.default) and
                  not Map.has_key?(supplied, arg.name),
                do: arg.name

          if required != [] do
            "Read action #{inspect(action)} on #{inspect(destination)} requires arguments #{inspect(required)}. An aggregate's read action must accept an empty input or receive arguments from its relationship."
          end

        {:error, %NoSuchAction{action: action}} ->
          "No read action #{inspect(action)} exists on #{inspect(destination)} for aggregate #{inspect(aggregate.name)}."

        {:error, error} ->
          "Aggregate #{inspect(aggregate.name)}: #{Exception.message(error)}"
      end

    terminal_errors =
      if message, do: [read_action_location(module, aggregate, destination, message)], else: []

    terminal_errors ++ path_action_errors(module, aggregate, destination, result)
  end

  defp path_action_errors(
         module,
         %{relationship_path: [_ | _] = path} = aggregate,
         destination,
         terminal
       ) do
    case Aggregate.validate_path(module, path, aggregate.read_action) do
      {:error, %type{relationship_path: [_ | _] = failing_path, resource: target} = error}
      when type in [NoReadAction, NoSuchAction] ->
        if failing_path == path and target == destination and
             match?({:error, %{__struct__: ^type}}, terminal) do
          []
        else
          message = "Aggregate #{inspect(aggregate.name)}: #{Exception.message(error)}"
          [read_action_path_location(module, aggregate, failing_path, message)]
        end

      _ ->
        []
    end
  end

  defp path_action_errors(_module, _aggregate, _destination, _terminal), do: []

  defp read_action_location(module, %{read_action: action} = aggregate, _destination, message)
       when not is_nil(action),
       do: invalid_reference(module, aggregate, :read_action, action, message)

  defp read_action_location(module, %{relationship_path: [_ | _] = path} = aggregate, _, message),
    do: read_action_path_location(module, aggregate, path, message)

  defp read_action_location(module, aggregate, destination, message),
    do: invalid_reference(module, aggregate, :relationship_path, destination, message)

  defp read_action_path_location(module, aggregate, path, message) do
    DslError.exception(
      module: module,
      location: Entity.property_anno(aggregate, :relationship_path) || Entity.anno(aggregate),
      message: message,
      path: [:aggregates, aggregate.name, :relationship_path, List.last(path), length(path) - 1]
    )
  end

  defp join_filter_errors(aggregate, module) do
    for join <- aggregate.join_filters,
        {resource, hop, index} <-
          List.wrap(missing_hop(module, List.wrap(join.relationship_path), 0)) do
      DslError.exception(
        module: module,
        location: Entity.property_anno(join, :relationship_path) || Entity.anno(join),
        path: [:aggregates, aggregate.name, :join_filter, hop, index],
        message: "No such relationship: #{inspect(resource)}.#{hop} in join_filter"
      )
    end
  end

  defp missing_hop(resource, [hop | rest], index) do
    case Info.relationship(resource, hop) do
      nil -> {resource, hop, index}
      relationship -> missing_hop(relationship.destination, rest, index + 1)
    end
  end

  defp missing_hop(_resource, [], _index), do: nil

  defp invalid_reference(module, aggregate, option, value, message) do
    DslError.exception(
      module: module,
      location: Entity.property_anno(aggregate, option) || Entity.anno(aggregate),
      message: message,
      path: [:aggregates, aggregate.name, option, value]
    )
  end
end
