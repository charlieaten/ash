# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.PolicyDiagnostics do
  @moduledoc false

  alias Ash.SparkFile.Parser
  alias Ash.SparkFile.Parser.Node

  def references(%Node{children: children}), do: policy_sections(children || [])

  defp policy_sections(nodes) do
    Enum.flat_map(nodes, fn
      %Node{name: "dsl", children: children} ->
        policy_sections(children || [])

      %Node{name: name, children: children} when name in ["policies", "field_policies"] ->
        policy_checks(children || [])

      _ ->
        []
    end)
  end

  defp policy_checks(nodes) do
    Enum.flat_map(nodes, fn node ->
      checks =
        node.arguments
        |> Enum.with_index()
        |> Enum.flat_map(fn {argument, index} -> calls(argument, [index], node) end)

      checks ++ policy_checks(node.children || [])
    end)
  end

  defp calls({:option, _, value}, path, node), do: calls(value, path, node)
  defp calls({:list, values}, path, node), do: calls(values, path, node)

  defp calls(values, path, node) when is_list(values) do
    values
    |> Enum.with_index()
    |> Enum.flat_map(fn {value, index} -> calls(value, [index | path], node) end)
  end

  defp calls({:call, name, [target | options]}, path, node) do
    name =
      name
      |> String.replace_prefix("Elixir.", "")
      |> String.replace_prefix("Ash.Policy.Check.Builtins.", "")

    with true <- name in ["can_read", "relates_to_actor_via"],
         {:ok, relationships} <- static_path(target),
         {token, {line, column}} <- Map.get(node.behavior_call_tokens, path) do
      location = %{
        file: node.file,
        line: line,
        column: column,
        end_column: column + Parser.utf16_length(token)
      }

      [{location, name, relationships, explicit_action(options)}]
    else
      _ -> []
    end
  end

  defp calls(_value, _path, _node), do: []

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

    for {:resource, resource, attachments, checks} <- scopes,
        {supplied_by, checks} <- [
          {resource, checks} | Enum.map(attachments, &{&1, Map.get(fragments, &1, [])})
        ],
        {location, name, path, action} <- checks,
        Ash.Policy.Authorizer in Ash.Resource.Info.authorizers(resource),
        error = reference_error(resource, name, path, action) do
      context = if supplied_by != resource, do: " (applied to #{inspect(resource)})", else: ""
      Map.merge(location, %{severity: :error, message: "#{name}: #{error}#{context}"})
    end
  end

  defp reference_error(_resource, _name, [], _action),
    do: "expected a non-empty relationship path"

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
