# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Verifiers.ValidateArgumentsToCodeInterface do
  @moduledoc """
  Validate the arguments defined in the code interface
  and reject arguments that are not action attributes/arguments,
  or, for calculation interfaces, not calculation arguments or resource fields
  """
  use Spark.Dsl.Verifier

  alias Ash.Resource.Info
  alias Ash.Resource.Interface.CustomInput
  alias Spark.Dsl.{Entity, Verifier}
  alias Spark.Error.DslError

  @impl true
  def verify(dsl) do
    module = Verifier.get_persisted(dsl, :module)
    attributes = Info.attributes(dsl)

    action_errors =
      Enum.flat_map(Info.interfaces(dsl), fn interface ->
        action = Info.action(dsl, interface.action || interface.name)

        action_errors(interface, action, attributes, module) ++
          lookup_errors(interface, action, dsl, module)
      end)

    calculation_errors =
      Enum.flat_map(Info.calculation_interfaces(dsl), &calculation_errors(&1, dsl, module))

    case action_errors ++ calculation_errors do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  @doc false
  def action_errors(interface, action, attributes, module) do
    attribute_names = MapSet.new(attributes, & &1.name)
    {public, private} = Enum.split_with(action.arguments, & &1.public?)
    action_arguments = MapSet.new(public, & &1.name)
    action_accepts = Map.get(action, :accept)
    accepted = MapSet.new(action_accepts || [])
    native_inputs = MapSet.union(action_arguments, accepted)
    private_only = private |> MapSet.new(& &1.name) |> MapSet.difference(native_inputs)
    custom_inputs = MapSet.new(interface.custom_inputs, & &1.name)

    positional_errors =
      for {arg, index} <- Enum.with_index(Enum.map(interface.args || [], &to_non_optional_arg/1)),
          error =
            (cond do
               excluded = excluded_arg_error(arg, interface) ->
                 excluded

               arg in custom_inputs or arg in action_arguments ->
                 nil

               arg in private_only ->
                 "#{inspect(arg)} is a private argument on action #{inspect(action.name)}."

               true ->
                 action_arg_error(arg, action, attribute_names, action_accepts, accepted)
             end),
          not is_nil(error) do
        invalid_argument(interface, module, index, error)
      end

    positional_errors ++
      transform_errors(interface, native_inputs, module, private_only) ++
      default_option_errors(interface, action, module)
  end

  @doc false
  def lookup_errors(
        %{get_by_identity: nil, get_by: fields} = interface,
        %{type: type},
        resource,
        module
      )
      when type in [:read, :update, :destroy] do
    for name <- List.wrap(fields),
        message = lookup_field_error(Info.field(resource, name), name) do
      DslError.exception(
        module: module,
        location: Entity.property_anno(interface, :get_by) || Entity.anno(interface),
        message: message,
        path: [:code_interface, interface.name, :get_by, name]
      )
    end
  end

  def lookup_errors(_interface, _action, _resource, _module), do: []

  defp lookup_field_error(%struct{filterable?: filterable?}, name)
       when struct in [Ash.Resource.Attribute, Ash.Resource.Calculation, Ash.Resource.Aggregate] do
    if filterable? == false,
      do: "Cannot use #{inspect(name)} in get_by because it is not filterable."
  end

  defp lookup_field_error(_field, name),
    do:
      "Cannot use #{inspect(name)} in get_by because it is not an attribute, calculation or aggregate."

  defp action_arg_error(arg, action, attributes, action_accepts, accepted) do
    cond do
      arg in attributes and not is_nil(action_accepts) and arg not in accepted ->
        "Cannot accept the attributes `#{inspect([arg])}` as args because they are not defined in the `accept` list of the `#{inspect(action.name)}` action, and are not listed as a custom input"

      arg not in attributes ->
        "Cannot accept the args `#{inspect([arg])}` because they are not arguments or attributes supported by the `#{inspect(action.name)}` action, and are not listed as a custom input"

      true ->
        nil
    end
  end

  @doc false
  def calculation_errors(interface, resource, module) do
    if calculation = Info.calculation(resource, interface.calculation) do
      arguments = MapSet.new(calculation.arguments, & &1.name)
      fields = resource |> Info.fields() |> MapSet.new(& &1.name)
      custom_inputs = MapSet.new(interface.custom_inputs, & &1.name)

      args = Enum.map(List.wrap(interface.args), &to_non_optional_calc_arg/1)

      positional_errors =
        for {arg, index} <- Enum.with_index(args),
            error =
              excluded_arg_error(calculation_argument_name(arg), interface) ||
                if(not valid_calc_arg?(arg, arguments, fields, custom_inputs),
                  do:
                    "Cannot accept the args `#{inspect([arg])}` because they are not arguments of the `#{inspect(interface.calculation)}` calculation or fields on the resource, and are not listed as a custom input"
                ) do
          invalid_argument(interface, module, index, error)
        end

      positional_errors ++ transform_errors(interface, arguments, module)
    else
      []
    end
  end

  defp default_option_errors(%{default_options: defaults} = interface, action, module)
       when is_list(defaults) and defaults != [] do
    schema = Ash.Resource.Interface.default_option_schema(action.type, interface)

    for {path, message} <- option_errors(defaults, schema, [], action) do
      DslError.exception(
        module: module,
        location: Entity.property_anno(interface, :default_options) || Entity.anno(interface),
        message: message,
        path: [:code_interface, interface.name, :default_options | path]
      )
    end
  end

  defp default_option_errors(_interface, _action, _module), do: []

  defp option_errors(options, schema, path, action) do
    Enum.flat_map(options, fn {name, value} ->
      option_path = path ++ [name]

      case Keyword.fetch(schema, name) do
        {:ok, definition} ->
          nested = definition[:keys]

          nested_errors =
            if is_list(nested) and Keyword.keyword?(value),
              do: option_errors(value, nested, option_path, action),
              else: []

          if nested_errors == [] do
            case Spark.Options.validate_single_value(definition[:type], name, value) do
              {:ok, value} when name == :private_arguments and is_map(value) ->
                private_argument_errors(value, action, option_path)

              {:ok, _value} ->
                []

              {:error, error} when name == :private_arguments and is_map(value) ->
                case private_argument_errors(value, action, option_path) do
                  [] -> [{option_path, Exception.message(error)}]
                  errors -> errors
                end

              {:error, error} ->
                [{option_path, Exception.message(error)}]
            end
          else
            nested_errors
          end

        :error ->
          [{option_path, "Unknown code interface default option #{inspect(name)}."}]
      end
    end)
  end

  defp private_argument_errors(values, action, path) do
    arguments = Map.new(action.arguments, &{&1.name, &1})

    Enum.flat_map(values, fn {key, value} ->
      argument = arguments[key]
      name = if is_atom(key), do: Atom.to_string(key), else: inspect(key)
      key_path = path ++ [name]

      cond do
        not is_atom(key) ->
          [{key_path, "Expected an atom key in private_arguments, got: #{inspect(key)}."}]

        is_nil(argument) ->
          [
            {key_path,
             "Unknown private argument #{inspect(key)} on action #{inspect(action.name)}."}
          ]

        argument.public? ->
          [
            {key_path,
             "Argument #{inspect(key)} is public on action #{inspect(action.name)} and cannot be set using private_arguments."}
          ]

        true ->
          for reason <- private_default_errors(argument, value) do
            {key_path ++ [:value],
             "Invalid default for private argument #{inspect(key)} on action #{inspect(action.name)}: #{reason}"}
          end
      end
    end)
  end

  defp private_default_errors(argument, value) do
    %{type: type, constraints: constraints, allow_nil?: allow_nil?} = argument

    if Ash.Type.Helpers.static_input?(type, constraints) do
      value = Ash.Type.Helpers.handle_indexed_maps(type, value)

      with {:ok, casted} <- Ash.Type.cast_input(type, value, constraints),
           {:ok, constrained} <- Ash.Type.apply_constraints(type, casted, constraints) do
        if is_nil(constrained) && !allow_nil?, do: ["must not be nil"], else: []
      else
        {:error, errors} ->
          private_default_reasons(errors, argument.sensitive?)

        _ ->
          ["is invalid"]
      end
    else
      []
    end
  end

  defp private_default_reasons(_errors, true), do: ["is invalid"]

  defp private_default_reasons(errors, false) do
    errors
    |> Ash.Helpers.flatten_preserving_keywords()
    |> Enum.map(fn
      reason when is_binary(reason) ->
        reason

      reason when is_exception(reason) ->
        Exception.message(reason)

      opts when is_list(opts) ->
        Ash.Error.Unknown.UnknownError.exception(
          error: opts[:message] || "is invalid",
          vars: opts
        )
        |> Exception.message()

      _ ->
        "is invalid"
    end)
  end

  defp calculation_argument_name({:ref, _name}), do: nil
  defp calculation_argument_name(:_record), do: nil
  defp calculation_argument_name({:arg, name}), do: name
  defp calculation_argument_name(name), do: name

  defp excluded_arg_error(name, interface) do
    if not is_nil(name) and name in interface.exclude_inputs do
      "Cannot accept #{inspect(name)} as a positional argument because it is listed in exclude_inputs."
    end
  end

  defp transform_errors(interface, inputs, module, private_only \\ MapSet.new()) do
    declarations = Enum.map(interface.custom_inputs, &{&1.name, &1.transform && &1.transform.to})

    declared_inputs =
      Enum.reduce(declarations, inputs, fn {name, _target}, acc -> MapSet.put(acc, name) end)

    scopes = CustomInput.transform_target_scopes(declarations, inputs)

    for {%{name: input, transform: %{to: target} = transform}, {_, reachable}} <-
          Enum.zip(interface.custom_inputs, scopes),
        not is_nil(target) and not MapSet.member?(reachable, target) do
      reason =
        cond do
          target in private_only ->
            "it is a private argument on the target action."

          target in declared_inputs ->
            "it cannot reach an input to the target action or calculation. Custom inputs are processed in declaration order."

          true ->
            "it is not an input to the target action or calculation."
        end

      DslError.exception(
        module: module,
        location: Entity.property_anno(transform, :to) || Entity.anno(transform),
        message:
          "Cannot transform custom input #{inspect(input)} to #{inspect(target)} because #{reason}",
        path: [:code_interface, interface.name, :custom_input, input, :transform, :to, target]
      )
    end
  end

  defp invalid_argument(interface, module, index, message) do
    DslError.exception(
      module: module,
      location: Entity.property_anno(interface, :args) || Entity.anno(interface),
      message: message,
      path: [:code_interface, interface.name, :args, index]
    )
  end

  defp to_non_optional_arg({:optional, interface_arg}), do: interface_arg

  defp to_non_optional_arg(interface_arg), do: interface_arg

  defp to_non_optional_calc_arg({:optional, interface_arg}), do: interface_arg
  defp to_non_optional_calc_arg({:optional, interface_arg, _default}), do: interface_arg
  defp to_non_optional_calc_arg(interface_arg), do: interface_arg

  defp valid_calc_arg?(:_record, _argument_names, _field_names, _custom_input_names), do: true

  defp valid_calc_arg?({:arg, name}, argument_names, _field_names, _custom_input_names) do
    MapSet.member?(argument_names, name)
  end

  defp valid_calc_arg?({:ref, name}, _argument_names, field_names, _custom_input_names) do
    MapSet.member?(field_names, name)
  end

  defp valid_calc_arg?(name, argument_names, field_names, custom_input_names) do
    MapSet.member?(argument_names, name) or MapSet.member?(field_names, name) or
      MapSet.member?(custom_input_names, name)
  end
end
