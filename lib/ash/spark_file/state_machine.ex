# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>

# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.StateMachine do
  @moduledoc """
  An opt-in Spark extension for AshStateMachine releases that lack Spark helper metadata.

  With AshStateMachine installed, register this module as a Spark resource extension.
  A state_machine block selects the adapter and the native AshStateMachine provider.
  """

  use Spark.Dsl.Extension, sections: [], add_extensions: [AshStateMachine]

  @doc false
  def spark_file_behaviors do
    [
      change: [
        transition_state: [
          implementation: AshStateMachine.BuiltinChanges.TransitionState,
          qualifier: AshStateMachine.BuiltinChanges,
          editor: __MODULE__,
          arguments: [
            target: [type: :atom, required: true],
            recheck?: [type: :boolean, default: false]
          ]
        ],
        next_state: [
          implementation: AshStateMachine.BuiltinChanges.NextState,
          qualifier: AshStateMachine.BuiltinChanges,
          arguments: [recheck?: [type: :boolean, default: false]]
        ]
      ]
    ]
  end

  alias Ash.Resource.Info
  alias Ash.SparkFile.{ActionGuards, ExpressionDiagnostics, Parser}
  alias Ash.SparkFile.Completion.Compiled
  alias Ash.SparkFile.Parser.Node

  @doc false
  def spark_file_argument_values(:target, %{root: root, path: path, project: project} = context) do
    fragments =
      for %Node{name: "fragment", arguments: [name, "for", "resource"]} = node <- project,
          into: %{},
          do: {canonical_name(name), node}

    authored = Enum.find(project, &(&1.name == root.name and &1.arguments == root.arguments))
    callers = Map.get(context, :shared_change_callers, fn -> [] end).()

    targets =
      case callers do
        [] ->
          machine =
            [root, authored]
            |> Enum.reject(&is_nil/1)
            |> machine_context(fragments)

          direct_action_targets(path, authored, machine)

        callers ->
          callers
          |> Enum.map(fn {resource, action} ->
            machine = machine_context([resource], fragments)
            MapSet.new(action_targets(action, machine))
          end)
          |> Enum.reduce(&MapSet.intersection/2)
          |> MapSet.to_list()
      end

    targets
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&{:symbol, &1})
  end

  def spark_file_argument_values(_key, _context), do: []

  defp machine_context(declarations, fragments) do
    machines = Enum.flat_map(declarations, &machines(&1, fragments, MapSet.new()))
    initial = Enum.flat_map(machines, & &1.initial)
    transitions = Enum.flat_map(machines, & &1.transitions)

    states =
      initial ++
        Enum.flat_map(machines, & &1.extra) ++
        Enum.flat_map(transitions, fn {_name, from, to} -> from ++ to end)

    %{initial: initial, transitions: transitions, states: Enum.reject(states, &(&1 == "*"))}
  end

  defp direct_action_targets(path, root, machine) do
    case Enum.reject(path, &(&1.name == "dsl")) do
      [%Node{name: "actions"}, %Node{arguments: [{:symbol, name} | _]} = action, step | _] ->
        action = Parser.declaration_at(root && root.children, action) || action
        step = Parser.declaration_at(action.children, step) || step

        if ActionGuards.possible?(values(step, "where"), name) do
          info = %{
            name: name,
            type: action.name,
            upsert?: values(action, "upsert?") in ["true", true]
          }

          action_targets(info, machine)
        else
          machine.states
        end

      _ ->
        machine.states
    end
  end

  defp action_targets(%{type: "create", upsert?: true} = action, machine),
    do: Enum.filter(machine.initial, &(&1 in update_targets(action, machine)))

  defp action_targets(%{type: "create"}, machine), do: machine.initial
  defp action_targets(%{type: "update"} = action, machine), do: update_targets(action, machine)
  defp action_targets(_action, machine), do: machine.states

  defp update_targets(%{name: name}, %{transitions: transitions, states: states}) do
    for {action, _from, to} <- transitions, action in [name, "*"], value <- to, reduce: [] do
      result -> if value == "*", do: states ++ result, else: [value | result]
    end
  end

  defp machines(node, fragments, seen) do
    own =
      for %Node{name: "state_machine"} = machine <- unwrap_sections(node.children) do
        transitions =
          for %Node{name: "transitions", children: entries} <- machine.children || [],
              %Node{name: "transition", arguments: [{:symbol, action} | _]} = transition <-
                entries || [] do
            {action, atoms(values(transition, "from")), atoms(values(transition, "to"))}
          end

        %{
          initial: atoms(values(machine, "initial_states")),
          extra: atoms(values(machine, "extra_states")),
          transitions: transitions
        }
      end

    own ++ inherited_machines(Parser.resource_fragments(node), fragments, seen)
  end

  defp inherited_machines(names, fragments, seen) do
    for name <- names,
        name = canonical_name(name),
        not MapSet.member?(seen, name),
        machine <- inherited_machine(name, fragments, MapSet.put(seen, name)) do
      machine
    end
  end

  defp inherited_machine(name, fragments, seen) do
    case Map.fetch(fragments, name) do
      {:ok, fragment} ->
        machines(fragment, fragments, seen)

      :error ->
        case Compiled.fragment(name) do
          {:ok, config, attachments} ->
            initial = Spark.Dsl.Extension.get_opt(config, [:state_machine], :initial_states, [])
            extra = Spark.Dsl.Extension.get_opt(config, [:state_machine], :extra_states, [])

            transitions =
              for transition <-
                    Spark.Dsl.Extension.get_entities(config, [:state_machine, :transitions]) do
                {to_string(transition.action), atoms(transition.from), atoms(transition.to)}
              end

            [%{initial: atoms(initial), extra: atoms(extra), transitions: transitions}] ++
              inherited_machines(attachments, fragments, seen)

          :error ->
            []
        end
    end
  end

  defp unwrap_sections(nodes) do
    Enum.flat_map(nodes || [], fn
      %Node{name: "dsl", children: children} -> unwrap_sections(children)
      node -> [node]
    end)
  end

  defp values(node, name) do
    Enum.find_value(List.wrap(node.children), fn
      %Node{name: ^name, arguments: [value]} -> value
      _ -> nil
    end) ||
      Enum.find_value(node.arguments, fn
        {:option, key, value} when key in [name, {:symbol, name}, {:string, name}] -> value
        _ -> nil
      end)
  end

  defp atoms({:list, entries}), do: atoms(entries)
  defp atoms({:symbol, name}), do: [name]
  defp atoms(name) when is_atom(name) and not is_nil(name), do: [Atom.to_string(name)]
  defp atoms(entries) when is_list(entries), do: Enum.flat_map(entries, &atoms/1)
  defp atoms(_), do: []

  defp canonical_name(name) when is_atom(name), do: name |> Atom.to_string() |> canonical_name()
  defp canonical_name(name), do: String.replace_prefix(name, "Elixir.", "")

  @doc false
  def spark_file_diagnostics(resource, entries, generated_file) do
    info = AshStateMachine.Info

    for {action, changes} <- change_groups(resource),
        %Ash.Resource.Change{change: {AshStateMachine.BuiltinChanges.TransitionState, opts}} =
          change <- changes,
        target when is_atom(target) and not is_nil(target) <- [opts[:target]],
        annotation =
          Spark.Dsl.Entity.property_anno(change, :change) || Spark.Dsl.Entity.anno(change),
        source = ExpressionDiagnostics.expression_source(annotation, entries, generated_file),
        not is_nil(source),
        error = target_error(info, resource, action, change.where, target),
        uniq: true do
      token =
        Enum.find(source.expression_reference_tokens, fn {spelling, _position} ->
          spelling == inspect(target)
        end)

      location =
        case token do
          {spelling, {line, column}} ->
            %{line: line, column: column, end_column: column + Parser.utf16_length(spelling)}

          nil ->
            Map.take(source, [:line, :column, :end_column])
        end

      Map.merge(location, %{
        file: source.file,
        severity: :error,
        message: "transition_state: #{error} on #{inspect(resource)}"
      })
    end
  end

  defp change_groups(resource) do
    [
      {nil, Info.changes(resource)}
      | Enum.map(Info.pipelines(resource), &{nil, &1.changes}) ++
          Enum.map(Info.actions(resource), &{&1, Info.action_changes(resource, &1)})
    ]
  end

  defp target_error(info, resource, action, guard, target) do
    cond do
      target not in apply(info, :state_machine_all_states, [resource]) ->
        "unknown state #{inspect(target)}"

      action && ActionGuards.possible?(guard, action.name) &&
          not allowed_target?(info, resource, action, target) ->
        "state #{inspect(target)} is not a target of action #{inspect(action.name)}"

      true ->
        nil
    end
  end

  defp allowed_target?(info, resource, %{type: :create} = action, target) do
    target in apply(info, :state_machine_initial_states!, [resource]) and
      (not action.upsert? or transition_target?(info, resource, action.name, target))
  end

  defp allowed_target?(info, resource, %{type: :update, name: name}, target),
    do: transition_target?(info, resource, name, target)

  defp allowed_target?(_info, _resource, _action, _target), do: true

  defp transition_target?(info, resource, name, target) do
    Enum.any?(apply(info, :state_machine_transitions, [resource, name]), fn transition ->
      target in List.wrap(transition.to)
    end)
  end
end
