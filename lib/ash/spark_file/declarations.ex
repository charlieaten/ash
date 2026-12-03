# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Declarations do
  @moduledoc false

  import Ash.SparkFile, only: [call: 2, error!: 2, module!: 2]
  alias Ash.SparkFile.{Expression, Parser.Node}

  @extensions %{
    resource: [
      {Ash.Resource.Dsl, nil},
      {Ash.Policy.Authorizer, :authorizers},
      {Ash.Notifier.PubSub, :notifiers},
      {Ash.DataLayer.Ets, :data_layer},
      {Ash.DataLayer.Mnesia, :data_layer}
    ],
    domain: [{Ash.Domain.Dsl, nil}, {Ash.Policy.Authorizer, :authorizers}],
    typed_struct: [{Ash.TypedStruct.Dsl, nil}],
    signals: [{Ash.Signals.Dsl, nil}],
    reactor: [{Ash.Reactor, nil}, {Reactor.Dsl, nil}]
  }

  @hosts %{
    resource: Ash.Resource,
    domain: Ash.Domain,
    typed_struct: Ash.TypedStruct,
    signals: Ash.Signals,
    reactor: Reactor
  }

  def emit(scope, %Node{arguments: [], children: declarations}, bindings)
      when is_list(declarations) do
    Enum.reduce(declarations, {[], []}, fn
      %Node{name: "use_options", arguments: [], children: children}, {options, body}
      when is_list(children) ->
        {Keyword.merge(options, Enum.map(children, &use_option!(&1, scope, bindings))), body}

      declaration, {options, body} ->
        owner = schema_owner!(scope, declaration)
        {enable_extension(options, owner), [emit_node(declaration, bindings) | body]}
    end)
    |> then(fn {options, body} -> {options, Enum.reverse(body)} end)
  end

  def emit(_scope, node, _bindings), do: error!(node, "expected a dsl block")

  defp use_option!(%Node{name: name, arguments: [value], children: nil} = node, scope, bindings) do
    name = identifier!(node, name)
    host = Map.fetch!(@hosts, scope)
    kinds = host.__info__(:attributes)[:spark_extension_kinds] || []

    if !(name in [:extensions, :fragments | kinds] or Keyword.has_key?(host.opt_schema(), name)),
      do: error!(node, "unknown Ash use option #{inspect(name)}")

    {name, value!(value, node, bindings)}
  end

  defp use_option!(node, _scope, _bindings),
    do: error!(node, "expected an Ash use option and one value")

  defp schema_owner!(scope, node) do
    Enum.find(Map.fetch!(@extensions, scope), fn {extension, _option} ->
      Enum.any?(extension.sections(), fn section ->
        Atom.to_string(section.name) == node.name or
          (section.top_level? == true and
             (Enum.any?(section.schema, fn {name, _} -> Atom.to_string(name) == node.name end) or
                Enum.any?(section.entities, &(Atom.to_string(&1.name) == node.name)) or
                Enum.any?(section.sections, &(Atom.to_string(&1.name) == node.name))))
      end) or reactor_entity?(extension, node.name)
    end) || error!(node, "unknown core #{scope} DSL section '#{node.name}'")
  end

  defp reactor_entity?(Ash.Reactor, name) do
    Enum.any?(Ash.Reactor.dsl_patches(), &(Atom.to_string(&1.entity.name) == name))
  end

  defp reactor_entity?(_extension, _name), do: false

  defp enable_extension(options, {_extension, nil}), do: options

  defp enable_extension(options, {extension, :data_layer}),
    do: Keyword.put(options, :data_layer, extension)

  defp enable_extension(options, {extension, key}) do
    Keyword.update(options, key, [extension], &Enum.uniq(List.wrap(&1) ++ [extension]))
  end

  defp emit_node(%Node{name: name, arguments: arguments, children: children} = node, bindings) do
    name = identifier!(node, name)

    {positional, options} =
      Enum.split_while(arguments, fn value -> !match?({:option, _, _}, value) end)

    positional = Enum.map(positional, &value!(&1, node, bindings))
    options = Enum.map(options, &pair!(&1, node, bindings))

    options =
      if is_list(children) do
        options ++ [do: {:__block__, [], Enum.map(children, &emit_node(&1, bindings))}]
      else
        options
      end

    call(name, if(options == [], do: positional, else: positional ++ [options]))
  end

  defp value!({:string, value}, _node, _bindings), do: value
  defp value!({:symbol, name}, node, _bindings), do: identifier!(node, name)

  defp value!({:tuple, values}, node, bindings),
    do: {:{}, [], Enum.map(values, &value!(&1, node, bindings))}

  defp value!({:map, entries}, node, bindings),
    do: {:%{}, [], Enum.map(entries, &map_entry!(&1, node, bindings))}

  defp value!({:option, _, _} = entry, node, bindings), do: pair!(entry, node, bindings)

  defp value!({:call, "expr", [expression]}, node, bindings),
    do: call(:expr, [Expression.emit(expression, node, bindings)])

  defp value!({:call, "regex", arguments}, node, _bindings) do
    case arguments do
      [{:literal, pattern}] when is_binary(pattern) ->
        regex!(node, pattern, "")

      [{:literal, pattern}, {:literal, options}] when is_binary(pattern) and is_binary(options) ->
        regex!(node, pattern, options)

      _ ->
        error!(node, "expected regex(pattern) or regex(pattern, flags) with strings")
    end
  end

  defp value!({:call, "implementation", [{:reference, [name]}]}, node, bindings),
    do: Expression.binding!(name, node, bindings)

  defp value!({:call, name, args}, node, bindings) do
    {positional, options} =
      Enum.split_while(args, fn value -> !match?({:option, _, _}, value) end)

    positional = Enum.map(positional, &call_arg!(&1, node, bindings))

    options =
      Enum.map(options, fn
        {:option, key, value} -> {identifier!(node, key), call_arg!(value, node, bindings)}
        _ -> error!(node, "expected an option after a named argument")
      end)

    call(
      identifier!(node, name),
      if(options == [], do: positional, else: positional ++ [options])
    )
  end

  defp value!(values, node, bindings) when is_list(values),
    do: Enum.map(values, &value!(&1, node, bindings))

  defp value!(<<"-", _::binary>> = number, _node, _bindings), do: number!(number)

  defp value!(<<digit, _::binary>> = number, _node, _bindings) when digit in ?0..?9,
    do: number!(number)

  defp value!(<<letter, _::binary>> = module, node, _bindings) when letter in ?A..?Z,
    do: module!(node, module)

  defp value!(name, node, _bindings), do: identifier!(node, name)

  defp call_arg!({:reference, parts}, node, bindings),
    do: value!(Enum.join(parts, "."), node, bindings)

  defp call_arg!({:list, values}, node, bindings),
    do: Enum.map(values, &call_arg!(&1, node, bindings))

  defp call_arg!({:map, entries}, node, bindings),
    do: {:%{}, [], Enum.map(entries, &call_arg!(&1, node, bindings))}

  defp call_arg!({:entry, key, value}, node, bindings),
    do: {call_arg!(key, node, bindings), call_arg!(value, node, bindings)}

  defp call_arg!({:option, name, value}, node, bindings),
    do: {identifier!(node, name), call_arg!(value, node, bindings)}

  defp call_arg!({:literal, literal}, _node, _bindings), do: literal
  defp call_arg!(value, node, bindings), do: value!(value, node, bindings)

  defp map_entry!({:map_entry, key, value}, node, bindings),
    do: {value!(key, node, bindings), value!(value, node, bindings)}

  defp map_entry!(entry, node, bindings), do: pair!(entry, node, bindings)

  defp pair!({:option, {:string, key}, value}, node, bindings),
    do: {key, value!(value, node, bindings)}

  defp pair!({:option, key, value}, node, bindings),
    do: {identifier!(node, key), value!(value, node, bindings)}

  defp pair!(_entry, node, _bindings), do: error!(node, "expected a named option")

  defp identifier!(node, name) do
    if is_binary(name) and Regex.match?(~r/\A[A-Za-z_][A-Za-z_0-9]*[?!]?\z/, name) do
      String.to_atom(name)
    else
      error!(node, "expected a DSL name, got #{inspect(name)}")
    end
  end

  defp regex!(node, pattern, options) do
    case Regex.compile(pattern, options) do
      {:ok, _} -> {{:., [], [Regex, :compile!]}, [], [pattern, options]}
      {:error, error} -> error!(node, "invalid regex: #{inspect(error)}")
    end
  end

  defp number!(number) do
    if String.contains?(number, "."), do: String.to_float(number), else: String.to_integer(number)
  end
end
