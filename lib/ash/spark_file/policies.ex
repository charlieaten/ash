# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Policies do
  @moduledoc false

  import Ash.SparkFile, only: [block: 3, call: 2, error!: 2, name!: 2]
  alias Ash.SparkFile.{Expression, Parser.Node}

  @rules %{
    "authorize_if" => :authorize_if,
    "authorize_unless" => :authorize_unless,
    "forbid_if" => :forbid_if,
    "forbid_unless" => :forbid_unless
  }
  @checks %{
    "action_type" => :action_type,
    "relating_to_actor" => :relating_to_actor,
    "relates_to_actor_via" => :relates_to_actor_via
  }

  def emit(%Node{arguments: [], children: policies}, bindings) when is_list(policies) do
    block(:policies, [], Enum.map(policies, &policy!(&1, bindings)))
  end

  def emit(node, _bindings), do: error!(node, "expected a policies block")

  defp policy!(%Node{name: "policy", arguments: [condition], children: checks} = node, bindings)
       when is_list(checks) do
    block(:policy, [check!(condition, node, bindings)], Enum.map(checks, &rule!(&1, bindings)))
  end

  defp policy!(node, _bindings),
    do: error!(node, "expected a policy with a condition and a block")

  defp rule!(%Node{name: name, arguments: [check], children: nil} = node, bindings)
       when is_map_key(@rules, name) do
    call(Map.fetch!(@rules, name), [check!(check, node, bindings)])
  end

  defp rule!(node, _bindings), do: error!(node, "expected an authorization rule with one check")

  defp check!({:call, "expr", [expression]}, node, bindings),
    do: call(:expr, [Expression.emit(expression, node, bindings)])

  defp check!({:call, "actor_present", []}, _node, _bindings), do: call(:actor_present, [])

  defp check!({:call, name, [{:reference, [argument]}]}, node, _bindings)
       when is_map_key(@checks, name) do
    call(Map.fetch!(@checks, name), [name!(node, argument)])
  end

  defp check!(check, node, _bindings),
    do: error!(node, "unsupported policy check #{inspect(check)}")
end
