# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.ActionGuards do
  @moduledoc false

  alias Ash.Resource.Validation

  def possible?(conditions, action) do
    evaluate(conditions, to_string(action)) != false
  end

  def reachable_conditions(conditions, action) do
    action = to_string(action)

    Stream.transform(List.wrap(conditions), true, fn
      condition, true -> {[condition], evaluate(condition, action) != false}
      _condition, false -> {:halt, false}
    end)
  end

  def before_condition(conditions, nil), do: conditions
  def before_condition(conditions, index), do: conditions |> wrap_conditions() |> Enum.take(index)

  defp evaluate(nil, _action), do: true
  defp evaluate({:list, conditions}, action), do: evaluate(conditions, action)

  defp evaluate(conditions, action) when is_list(conditions) do
    combine(conditions, action, false)
  end

  defp evaluate({:call, name, [value]}, action) do
    name =
      name
      |> String.replace_prefix("Elixir.", "")
      |> String.replace_prefix("Ash.Resource.Validation.Builtins.", "")

    case name do
      "action_is" -> matches_action(value, action)
      "all" -> combine(wrap_conditions(value), action, false)
      "any" -> combine(wrap_conditions(value), action, true)
      "negate" -> negate(evaluate(value, action))
      _ -> :unknown
    end
  end

  defp evaluate({Validation.ActionIs, opts}, action), do: matches_action(opts[:action], action)
  defp evaluate({Validation.All, opts}, action), do: combine(opts[:validations], action, false)
  defp evaluate({Validation.Any, opts}, action), do: combine(opts[:validations], action, true)

  defp evaluate({Validation.Negate, opts}, action),
    do: negate(evaluate(opts[:validation], action))

  defp evaluate(_, _action), do: :unknown

  defp wrap_conditions({:list, conditions}), do: conditions
  defp wrap_conditions(conditions), do: List.wrap(conditions)

  defp matches_action(value, action) do
    names =
      Enum.map(wrap_conditions(value), fn
        {:symbol, name} -> name
        name when is_atom(name) and not is_nil(name) -> Atom.to_string(name)
        _ -> nil
      end)

    cond do
      action in names -> true
      nil in names or names == [] -> :unknown
      true -> false
    end
  end

  # Only built-in results that establish reachability affect the editor.
  # Other validations may depend on input or run application code.
  defp combine(conditions, action, decisive) do
    conditions
    |> List.wrap()
    |> Enum.reduce_while(not decisive, fn condition, current ->
      case evaluate(condition, action) do
        ^decisive -> {:halt, decisive}
        :unknown -> {:cont, :unknown}
        _ -> {:cont, current}
      end
    end)
  end

  defp negate(:unknown), do: :unknown
  defp negate(value), do: not value
end
