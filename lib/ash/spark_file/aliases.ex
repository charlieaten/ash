# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT
defmodule Ash.SparkFile.Aliases do
  @moduledoc false

  alias Ash.SparkFile.{Expression, Parser, Parser.Node}

  import Parser, only: [module_name?: 1]

  @module_alias ~r/\A[A-Z][A-Za-z_0-9]*(?:\.[A-Z][A-Za-z_0-9]*)*\z/

  def compiled_module(name) when is_binary(name) do
    if Regex.match?(@module_alias, name), do: module_atom(name)
  end

  def compiled_module(_), do: nil

  defp module_atom("Elixir." <> _ = name), do: existing_or_compiled_atom(name)
  defp module_atom(name), do: existing_or_compiled_atom("Elixir." <> name)

  defp existing_or_compiled_atom(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError ->
      # The code path may contain a BEAM that has not been loaded in this VM.
      # An editor request should only intern names found on the code path.
      case :code.where_is_file(String.to_charlist(name <> ".beam")) do
        :non_existing -> nil
        _path -> String.to_atom(name)
      end
  end

  def resolve([%Node{name: "spark"} = version | nodes], mode),
    do: [version | resolve_file(nodes, mode)]

  def resolve(nodes, :editor), do: resolve_file(nodes, :editor)
  def resolve(nodes, :strict), do: nodes

  defp resolve_file(nodes, mode) do
    {nodes, _aliases} = Enum.map_reduce(nodes, %{}, &file_entry(&1, &2, mode))
    Enum.reject(nodes, &is_nil/1)
  end

  defp file_entry(%Node{name: "alias"} = node, aliases, mode),
    do: {nil, define(node, aliases, nil, mode)}

  defp file_entry(%Node{} = node, aliases, mode) do
    arguments = expand(node.arguments, aliases, mode)

    node =
      %{node | arguments: arguments}
      |> expand_constraint_locations(aliases, mode)
      |> expand_expression_argument_scopes(aliases)
      |> record_scope(aliases, mode)

    case node do
      %Node{children: children} when is_list(children) ->
        owner = List.first(arguments)

        {children, _aliases} =
          Enum.map_reduce(children, aliases, fn
            %Node{name: "alias"} = child, aliases ->
              {nil, define(child, aliases, owner, mode)}

            child, aliases ->
              {expand(child, aliases, mode), aliases}
          end)

        {%{node | children: Enum.reject(children, &is_nil/1)}, aliases}

      _ ->
        {node, aliases}
    end
  end

  defp define(%Node{arguments: arguments, children: nil} = node, aliases, owner, mode) do
    bindings =
      case arguments do
        [{:alias_group, prefix, [_ | _] = members}] ->
          prefix = alias_target(prefix, aliases, owner)

          if module_name?(prefix) and Enum.all?(members, &module_name?/1) do
            Enum.map(members, fn member -> {last_segment(member), prefix <> "." <> member} end)
          end

        [target] ->
          target = alias_target(target, aliases, owner)
          if module_name?(target), do: [{last_segment(target), target}]

        [target, {:option, key, name}] when key in ["as", {:string, "as"}, {:symbol, "as"}] ->
          target = alias_target(target, aliases, owner)

          if module_name?(target) and module_name?(name) and not String.contains?(name, ".") do
            [{name, target}]
          end

        _ ->
          nil
      end

    if bindings do
      Map.merge(aliases, Map.new(bindings))
    else
      invalid_alias(node, aliases, mode)
    end
  end

  defp define(node, aliases, _owner, mode), do: invalid_alias(node, aliases, mode)

  defp invalid_alias(node, _aliases, :strict),
    do: error!(node, "expected alias Module or alias Module, as: Name")

  defp invalid_alias(_node, aliases, :editor), do: aliases

  defp alias_target("__MODULE__", _aliases, owner), do: owner

  defp alias_target({:local_module, suffix}, _aliases, owner) when is_binary(owner),
    do: owner <> "." <> suffix

  defp alias_target(target, aliases, _owner), do: expand(target, aliases, :strict)

  defp expand(%Node{name: "alias"} = node, _aliases, :strict),
    do: error!(node, "aliases belong at file level or directly inside a declaration")

  defp expand(%Node{} = node, aliases, mode) do
    %{
      node
      | arguments: expand(node.arguments, aliases, mode),
        children: expand(node.children, aliases, mode)
    }
    |> expand_constraint_locations(aliases, mode)
    |> expand_expression_argument_scopes(aliases)
    |> record_scope(aliases, mode)
  end

  defp expand({kind, _} = value, _aliases, _mode)
       when kind in [:literal, :string, :symbol, :text],
       do: value

  defp expand({:option, name, value}, aliases, mode),
    do: {:option, name, expand(value, aliases, mode)}

  defp expand({:reference, parts}, aliases, _mode) do
    path = parts |> Enum.join(".") |> replace_prefix(aliases)
    {:reference, String.split(path, ".")}
  end

  defp expand({:unresolved_pin, value, file, position}, aliases, mode) do
    case value |> expand(aliases, mode) |> Expression.resolve_pin(file, position) do
      {:unresolved_pin, _, _, _} when mode == :strict -> Expression.invalid_pin!(file, position)
      resolved -> resolved
    end
  end

  defp expand({:call, name, arguments}, aliases, mode) do
    Expression.resolve_call(replace_prefix(name, aliases), expand(arguments, aliases, mode))
  end

  defp expand(values, aliases, mode) when is_list(values),
    do: Enum.map(values, &expand(&1, aliases, mode))

  defp expand(tuple, aliases, mode) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> expand(aliases, mode) |> List.to_tuple()

  defp expand(name, aliases, _mode) when is_binary(name), do: replace_prefix(name, aliases)
  defp expand(value, _aliases, _mode), do: value

  defp expand_constraint_locations(node, aliases, mode) do
    locations =
      Enum.map(node.constraint_locations, fn {key, path, line, column, end_column} ->
        {key, expand(path, aliases, mode), line, column, end_column}
      end)

    %{node | constraint_locations: locations}
  end

  defp expand_expression_argument_scopes(node, aliases) when map_size(aliases) == 0, do: node

  defp expand_expression_argument_scopes(node, aliases) do
    calls =
      Enum.map(node.expression_argument_calls, fn {scopes, call} ->
        scopes =
          Enum.map(scopes, fn
            {:module, name} -> {:module, replace_prefix(name, aliases)}
            scope -> scope
          end)

        {scopes, call}
      end)

    %{node | expression_argument_calls: calls}
  end

  def completion_names(module, aliases) do
    canonical = String.replace_prefix(module, "Elixir.", "")

    resolved = module |> replace_prefix(aliases) |> String.replace_prefix("Elixir.", "")
    qualified = if resolved == canonical, do: module, else: "Elixir." <> canonical

    shortened =
      for {name, target} <- Enum.sort(aliases),
          target = String.replace_prefix(target, "Elixir.", ""),
          canonical == target or String.starts_with?(canonical, target <> ".") do
        String.replace_prefix(canonical, target, name)
      end

    Enum.uniq([qualified | shortened])
  end

  defp record_scope(node, aliases, :editor), do: %{node | completion_aliases: aliases}
  defp record_scope(node, _aliases, _mode), do: node

  defp replace_prefix("Elixir." <> _ = name, _aliases), do: name

  defp replace_prefix(name, aliases) do
    case String.split(name, ".", parts: 2) do
      [first, rest] -> Map.get(aliases, first, first) <> "." <> rest
      [first] -> Map.get(aliases, first, first)
    end
  end

  defp error!(node, message),
    do: Parser.error!(node.file, {"alias", {node.line, node.column}}, message)

  defp last_segment(name), do: name |> String.split(".") |> List.last()
end
