# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.PolicyDiagnostics do
  @moduledoc false

  alias Ash.Policy.{Check, FieldPolicy, Policy, PolicyGroup}
  alias Ash.Resource.Info
  alias Ash.SparkFile.{Aliases, Behaviors, ExpressionDiagnostics, Parser, Types}
  alias Ash.SparkFile.Parser.Node

  def references(%Node{children: children}), do: policy_sections(children || [])

  def selected_resources(path), do: Enum.reduce(path, nil, &restrict_resources/2)

  defp policy_sections(nodes) do
    Enum.flat_map(nodes, fn
      %Node{name: "dsl", children: children} ->
        policy_sections(children || [])

      %Node{name: name, children: children} when name in ["policies", "field_policies"] ->
        policy_checks(children || [], nil)

      _ ->
        []
    end)
  end

  defp policy_checks(nodes, inherited) do
    Enum.flat_map(nodes, fn node ->
      selected = restrict_resources(node, inherited)

      checks =
        node.arguments
        |> Enum.with_index()
        |> Enum.flat_map(fn {argument, index} -> calls(argument, [index], node) end)

      Enum.map(checks, &{selected, &1}) ++ policy_checks(node.children || [], selected)
    end)
  end

  defp restrict_resources(%Node{name: name} = node, inherited)
       when name in ["policy", "policy_group", "bypass"] do
    conditions =
      Enum.map(node.arguments, fn
        {:option, "condition", value} -> value
        argument -> argument
      end) ++
        for(
          %Node{name: "condition", arguments: [condition]} <- node.children || [],
          do: condition
        )

    conditions
    |> Enum.flat_map(&resource_conditions/1)
    |> Enum.reduce(inherited, fn resources, current ->
      if current, do: MapSet.intersection(current, resources), else: resources
    end)
  end

  defp restrict_resources(_node, inherited), do: inherited

  defp resource_conditions({:list, entries}), do: resource_conditions(entries)

  defp resource_conditions(entries) when is_list(entries),
    do: Enum.flat_map(entries, &resource_conditions/1)

  defp resource_conditions({:call, name, [target]}) do
    if policy_helper(name) == "resource" do
      case resource_names(target) do
        {:ok, names} -> [MapSet.new(names)]
        :error -> []
      end
    else
      []
    end
  end

  defp resource_conditions(_value), do: []

  defp resource_names({:list, values}), do: resource_names(values)

  defp resource_names(values) when is_list(values) do
    names =
      Enum.flat_map(values, fn value ->
        case resource_names(value) do
          {:ok, [name]} -> [name]
          _ -> []
        end
      end)

    if length(names) == length(values), do: {:ok, names}, else: :error
  end

  defp resource_names({:reference, parts}), do: resource_names(Enum.join(parts, "."))

  defp resource_names(<<letter, _::binary>> = name) when letter in ?A..?Z,
    do: {:ok, [String.replace_prefix(name, "Elixir.", "")]}

  defp resource_names(_value), do: :error

  defp calls({:option, _, value}, path, node), do: calls(value, path, node)
  defp calls({:list, values}, path, node), do: calls(values, path, node)

  defp calls(values, path, node) when is_list(values) do
    values
    |> Enum.with_index()
    |> Enum.flat_map(fn {value, index} -> calls(value, [index | path], node) end)
  end

  defp calls({:call, name, [target | options]}, path, node) do
    case policy_helper(name) do
      name when name in ["signal_in", "accessing_from"] ->
        module_reference_call(name, target, options, path, node)

      name when name in ["action", "just_created_with_action"] ->
        action_reference_calls(name, target, options, path, node)

      name
      when name in ["relating_to_actor", "changing_relationship", "changing_relationships"] ->
        relationship_reference_calls(name, target, options, path, node)

      "changing_attributes" ->
        changing_attribute_calls([target | options], path, node)

      name when name in ["selecting", "loading"] ->
        field_reference_call(name, target, options, path, node)

      name when name in ["can_read", "relates_to_actor_via"] ->
        with {:ok, relationships} <- static_path(target),
             token when not is_nil(token) <- Map.get(node.behavior_call_tokens, path) do
          [{token_location(node, token), name, relationships, explicit_action(options)}]
        else
          _ -> []
        end

      _ ->
        []
    end
  end

  defp calls(_value, _path, _node), do: []

  defp action_reference_calls(kind, {:symbol, action}, [], path, node),
    do: action_reference_tokens(kind, [action], path, node)

  defp action_reference_calls("action", values, [], path, node) do
    with {:ok, actions} <- static_path(values) do
      action_reference_tokens("action", actions, path, node)
    else
      _ -> []
    end
  end

  defp action_reference_calls(_kind, _target, _options, _path, _node), do: []

  defp action_reference_tokens(kind, actions, path, node) do
    for {action, token} <- Enum.zip(actions, reference_tokens(node, path)),
        do: {:action_reference, {kind, action}, token_location(node, token)}
  end

  defp relationship_reference_calls(helper, {:symbol, relationship}, [], path, node),
    do: relationship_reference_tokens(helper, [relationship], path, node)

  defp relationship_reference_calls("changing_relationships", values, [], path, node) do
    with {:ok, relationships} <- static_path(values) do
      relationship_reference_tokens("changing_relationships", relationships, path, node)
    else
      _ -> []
    end
  end

  defp relationship_reference_calls(_helper, _target, _options, _path, _node), do: []

  defp relationship_reference_tokens(helper, names, path, node) do
    for {name, token} <- Enum.zip(names, reference_tokens(node, path)),
        do: {token_location(node, token), helper, [name], nil}
  end

  defp changing_attribute_calls([{:list, entries}], path, node),
    do: changing_attribute_calls(entries, [0 | path], node)

  defp changing_attribute_calls(entries, path, node) do
    entries
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {{:symbol, name}, index} ->
        case Map.get(node.behavior_call_tokens, [{:argument, index} | path]) do
          {line, column, end_column} ->
            location = %{file: node.file, line: line, column: column, end_column: end_column}
            [{location, "changing_attributes", [name], nil}]

          _ ->
            []
        end

      {{:option, key, options}, index} ->
        entry_path = [index | path]
        name = attribute_option_name(key)

        case Map.get(node.behavior_call_tokens, [:key | entry_path]) do
          nil ->
            []

          token ->
            [
              {token_location(node, token), "changing_attributes", [name], nil}
              | changing_attribute_options(options, [1 | entry_path], node)
            ]
        end

      _ ->
        []
    end)
  end

  defp changing_attribute_options({:list, options}, path, node),
    do: changing_attribute_options(options, path, node)

  defp changing_attribute_options(options, path, node) when is_list(options) do
    allowed =
      Enum.map(Behaviors.changing_attributes_options(), fn {name, _} -> Atom.to_string(name) end)

    for {{:option, key, _}, index} <- Enum.with_index(options),
        name = attribute_option_name(key),
        name not in allowed,
        token = Map.get(node.behavior_call_tokens, [:key, index | path]) do
      {:changing_attribute_option, name, token_location(node, token)}
    end
  end

  defp changing_attribute_options(_options, _path, _node), do: []

  defp attribute_option_name({kind, name}) when kind in [:symbol, :string], do: name
  defp attribute_option_name(name), do: name

  defp field_reference_call("selecting", {:symbol, field}, [], path, node),
    do: field_reference_tokens("selecting", [field], path, node)

  defp field_reference_call("loading", target, [], path, node) do
    with {:ok, [_ | _] = fields} <- static_path(target) do
      field_reference_tokens("loading", fields, path, node)
    else
      _ -> []
    end
  end

  defp field_reference_call(_helper, _target, _options, _path, _node), do: []

  defp field_reference_tokens(helper, fields, path, node) do
    locations =
      node
      |> reference_tokens(path)
      |> Enum.take(length(fields))
      |> Enum.map(&token_location(node, &1))

    [{:field_reference, helper, Enum.zip(fields, locations)}]
  end

  defp module_reference_call(kind, target, [{:symbol, reference}], path, node) do
    with {:ok, [module]} <- resource_names(target),
         [module_token, reference_token | _] <- reference_tokens(node, path) do
      [
        {kind, module, reference, token_location(node, module_token),
         token_location(node, reference_token)}
      ]
    else
      _ -> []
    end
  end

  defp module_reference_call(_kind, _target, _options, _path, _node), do: []

  defp reference_tokens(node, path) do
    case Map.get(node.behavior_call_tokens, path) do
      {_, position} ->
        Enum.drop_while(node.expression_reference_tokens, &(elem(&1, 1) <= position))

      nil ->
        []
    end
  end

  defp token_location(node, {token, {line, column}}) do
    %{
      file: node.file,
      line: line,
      column: column,
      end_column: column + Parser.utf16_length(token)
    }
  end

  defp policy_helper(name) do
    name
    |> String.replace_prefix("Elixir.", "")
    |> String.replace_prefix("Ash.Policy.Check.Builtins.", "")
  end

  defp static_path({:symbol, name}), do: {:ok, [name]}
  defp static_path({:list, values}), do: static_path(values)

  defp static_path(values) when is_list(values) do
    names = for {:symbol, name} <- values, do: name
    if length(names) == length(values), do: {:ok, names}
  end

  defp static_path(_value), do: nil

  defp explicit_action([{:list, options}]), do: explicit_action(options)

  defp explicit_action(options) do
    Enum.find_value(options, fn
      {:option, key, {:symbol, action}}
      when key in ["action", {:symbol, "action"}, {:string, "action"}] ->
        action

      _ ->
        nil
    end)
  end

  def check(scopes) do
    fragments = for {:fragment, module, checks} <- scopes, into: %{}, do: {module, checks}

    references =
      for {kind, owner, attachments, checks} <- scopes,
          {supplied_by, checks} <- [
            {owner, checks} | Enum.map(attachments, &{&1, Map.get(fragments, &1, [])})
          ],
          {selected, {location, name, path, action}} <- checks,
          resource <- candidates(kind, owner, selected),
          policy_resource?(resource),
          error = reference_error(resource, name, path, action) do
        context = if supplied_by != resource, do: " (applied to #{inspect(resource)})", else: ""
        Map.merge(location, %{severity: :error, message: "#{name}: #{error}#{context}"})
      end

    changing_attribute_option_diagnostics =
      for scope <- scopes,
          {_, {:changing_attribute_option, name, location}} <- scope_checks(scope),
          uniq: true do
        Map.merge(location, %{
          severity: :error,
          message: "changing_attributes: unknown option :#{name}; use from: or to:"
        })
      end

    changing_attribute_option_diagnostics ++
      module_reference_diagnostics(scopes) ++
      action_reference_diagnostics(scopes, fragments) ++
      field_reference_diagnostics(scopes, fragments) ++ references
  end

  defp field_reference_diagnostics(scopes, fragments) do
    for {kind, owner, attachments, checks} <- scopes,
        {supplied_by, checks} <- [
          {owner, checks} | Enum.map(attachments, &{&1, Map.get(fragments, &1, [])})
        ],
        {selected, {:field_reference, helper, path}} <- checks,
        resource <- candidates(kind, owner, selected),
        policy_resource?(resource),
        {field, field_owner, location} <- [unknown_policy_field(resource, path)] do
      context = if supplied_by != resource, do: " (applied to #{inspect(resource)})", else: ""

      Map.merge(location, %{
        severity: :error,
        message: "#{helper}: unknown field :#{field} on #{inspect(field_owner)}#{context}"
      })
    end
  end

  defp unknown_policy_field(resource, [{field, location} | rest]) do
    if Info.resource?(resource) do
      case Info.field(resource, field) do
        nil ->
          {field, resource, location}

        %{destination: destination} ->
          unknown_policy_field(destination, rest)

        %Ash.Resource.Attribute{type: type} when rest != [] ->
          # A custom type can define its own load paths, while an embedded resource
          # has a field inventory Ash can resolve without executing application code.
          if embedded = Types.embedded_resource(type), do: unknown_policy_field(embedded, rest)

        _field ->
          nil
      end
    end
  end

  defp unknown_policy_field(_resource, []), do: nil

  defp action_reference_diagnostics(scopes, fragments) do
    for {kind, owner, attachments, checks} <- scopes,
        check <- checks ++ Enum.flat_map(attachments, &Map.get(fragments, &1, [])),
        {selected, {:action_reference, {helper, action}, location}} <- [check],
        resources = action_resources(kind, owner, selected),
        resources != [],
        not Enum.any?(resources, &matching_action?(&1, helper, action)),
        uniq: true do
      kind = if helper == "just_created_with_action", do: "create action", else: "action"

      Map.merge(location, %{
        severity: :error,
        message: "#{helper}: no #{kind} :#{action} on #{inspect(owner)}"
      })
    end
  end

  defp action_resources(:domain, domain, nil),
    do: Enum.filter(Ash.Domain.Info.resources(domain), &policy_resource?/1)

  defp action_resources(kind, owner, selected),
    do: kind |> candidates(owner, selected) |> Enum.filter(&policy_resource?/1)

  defp matching_action?(resource, helper, name) do
    Enum.any?(Ash.Resource.Info.actions(resource), fn action ->
      Atom.to_string(action.name) == name and (helper == "action" or action.type == :create)
    end)
  end

  defp module_reference_diagnostics(scopes) do
    for scope <- scopes,
        {_, {kind, module, reference, module_location, reference_location}} <- scope_checks(scope),
        diagnostic <-
          invalid_module_reference(kind, module, reference, module_location, reference_location),
        uniq: true,
        do: diagnostic
  end

  defp scope_checks({_, _, _, checks}), do: checks
  defp scope_checks({:fragment, _, checks}), do: checks
  defp scope_checks(_), do: []

  defp invalid_module_reference("signal_in", name, signal, module_location, signal_location) do
    module = Aliases.compiled_module(name)

    cond do
      is_nil(module) || !Code.ensure_loaded?(module) || !Spark.Dsl.is?(module, Ash.Signals) ->
        [
          Map.merge(module_location, %{
            severity: :error,
            message: "signal_in: unknown signal module #{name}"
          })
        ]

      Enum.any?(Ash.Signals.Info.signals(module), &(Atom.to_string(&1.name) == signal)) ->
        []

      true ->
        [
          Map.merge(signal_location, %{
            severity: :error,
            message: "signal_in: unknown signal :#{signal} in #{name}"
          })
        ]
    end
  end

  defp invalid_module_reference(
         "accessing_from",
         name,
         relationship,
         module_location,
         reference_location
       ) do
    module = Aliases.compiled_module(name)

    cond do
      is_nil(module) || !Code.ensure_loaded?(module) || !Ash.Resource.Info.resource?(module) ->
        [
          Map.merge(module_location, %{
            severity: :error,
            message: "accessing_from: unknown resource #{name}"
          })
        ]

      Enum.any?(
        Ash.Resource.Info.relationships(module),
        &(Atom.to_string(&1.name) == relationship)
      ) ->
        []

      true ->
        [
          Map.merge(reference_location, %{
            severity: :error,
            message: "accessing_from: unknown relationship :#{relationship} on #{name}"
          })
        ]
    end
  end

  def expression_errors(locations, generated_file) do
    entries = Map.new(Enum.flat_map(locations, & &1.entries), &{&1.first, &1})

    for %{policy_scope: {kind, owner, _attachments, _checks}} <- locations,
        resource <- expression_resources(kind, owner),
        policy_resource?(resource),
        section <- policy_sections_for(kind),
        policy <- Spark.Dsl.Extension.get_entities(owner, section),
        {annotation, expression, mode} <- policy_expressions(policy, resource),
        source = ExpressionDiagnostics.expression_source(annotation, entries, generated_file),
        diagnostic <- policy_expression_error(source, expression, resource, mode),
        uniq: true,
        do: diagnostic
  end

  defp policy_resource?(resource) do
    Ash.Resource.Info.resource?(resource) &&
      Ash.Policy.Authorizer in Ash.Resource.Info.authorizers(resource)
  end

  defp expression_resources(:resource, resource), do: [resource]
  defp expression_resources(:domain, domain), do: Ash.Domain.Info.resources(domain)

  defp policy_sections_for(:resource), do: [[:policies], [:field_policies]]
  defp policy_sections_for(:domain), do: [[:policies]]

  defp policy_expression_error(source, expression, resource, :authored),
    do: ExpressionDiagnostics.check_authored_expression(source, expression, resource)

  defp policy_expression_error(source, expression, resource, :explicit),
    do: ExpressionDiagnostics.check_expression(source, expression, resource)

  defp policy_expressions(%Check{check_module: module, check_opts: options} = check, _) do
    policy_option_expressions(module, options, Spark.Dsl.Entity.anno(check))
  end

  defp policy_expressions(%kind{condition: conditions, policies: checks} = policy, resource)
       when kind in [Policy, PolicyGroup, FieldPolicy] do
    conditions = List.wrap(conditions)

    if Enum.all?(conditions, &applies_to_resource?(&1, resource)) do
      annotation =
        Spark.Dsl.Entity.property_anno(policy, :condition) || Spark.Dsl.Entity.anno(policy)

      expressions =
        Enum.flat_map(conditions, fn {module, options} ->
          policy_option_expressions(module, options, annotation)
        end)

      expressions ++ Enum.flat_map(checks, &policy_expressions(&1, resource))
    else
      []
    end
  end

  defp policy_option_expressions(Check.Expression, options, annotation),
    do: [{annotation, options[:expr], :explicit}]

  defp policy_option_expressions(_module, options, annotation) do
    Enum.map(ExpressionDiagnostics.expression_values(options), &{annotation, &1, :authored})
  end

  defp applies_to_resource?({Check.Resource, options}, resource),
    do: resource in options[:resource]

  defp applies_to_resource?(_condition, _resource), do: true

  defp candidates(:resource, resource, selected) do
    if is_nil(selected) || MapSet.member?(selected, inspect(resource)), do: [resource], else: []
  end

  defp candidates(:domain, _domain, nil), do: []

  defp candidates(:domain, domain, selected),
    do: Enum.filter(Ash.Domain.Info.resources(domain), &MapSet.member?(selected, inspect(&1)))

  defp reference_error(_resource, _name, [], _action),
    do: "expected a non-empty relationship path"

  defp reference_error(resource, "changing_attributes", [name], nil) do
    if !Enum.any?(Info.attributes(resource), &(Atom.to_string(&1.name) == name)) do
      "unknown attribute :#{name} on #{inspect(resource)}"
    end
  end

  defp reference_error(resource, helper, [name], nil)
       when helper in ["relating_to_actor", "changing_relationship", "changing_relationships"] do
    case Enum.find(Ash.Resource.Info.relationships(resource), &(Atom.to_string(&1.name) == name)) do
      nil ->
        "unknown relationship :#{name} on #{inspect(resource)}"

      %{type: type} when helper == "relating_to_actor" and type != :belongs_to ->
        "relationship :#{name} on #{inspect(resource)} must be a belongs_to relationship"

      _relationship ->
        nil
    end
  end

  defp reference_error(resource, name, path, action) do
    case related_resource(resource, path) do
      {:error, message} ->
        message

      {:ok, destination} when name == "can_read" and is_binary(action) ->
        action_error(destination, action)

      _ ->
        nil
    end
  end

  defp related_resource(resource, path) do
    if Ash.Resource.Info.resource?(resource) do
      case path do
        [] ->
          {:ok, resource}

        [name | rest] ->
          case Enum.find(
                 Ash.Resource.Info.relationships(resource),
                 &(Atom.to_string(&1.name) == name)
               ) do
            nil ->
              {:error,
               "unknown relationship #{inspect(String.to_atom(name))} on #{inspect(resource)}"}

            relationship ->
              related_resource(relationship.destination, rest)
          end
      end
    end
  end

  defp action_error(destination, name) do
    action =
      Enum.find(
        Ash.Resource.Info.actions(destination),
        &(&1.type == :read && Atom.to_string(&1.name) == name)
      )

    cond do
      is_nil(action) ->
        "no read action #{inspect(String.to_atom(name))} on #{inspect(destination)}"

      Enum.any?(action.arguments, &(!&1.allow_nil? && is_nil(&1.default))) ->
        "read action #{inspect(action.name)} requires arguments on #{inspect(destination)}"

      true ->
        nil
    end
  end
end
