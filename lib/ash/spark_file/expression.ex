# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Expression do
  @moduledoc false

  import Ash.SparkFile, only: [call: 2, error!: 2, name!: 2]
  alias Ash.SparkFile.{Declarations, Identifier, Literal, Parser}
  require Literal

  @membership_precedence 6
  @range_precedence 7
  @operators %{
    "or" => {1, :or},
    "||" => {1, :||},
    "and" => {2, :and},
    "&&" => {2, :&&},
    "==" => {3, :==},
    "!=" => {3, :!=},
    ">" => {4, :>},
    "<" => {4, :<},
    ">=" => {4, :>=},
    "<=" => {4, :<=},
    "|>" => {5, :|>},
    "in" => {@membership_precedence, :in},
    "<>" => {@range_precedence, :<>},
    "+" => {8, :+},
    "-" => {8, :-},
    "*" => {9, :*},
    "/" => {9, :/}
  }

  @template_calls %{
    "actor" => {:actor, [1]},
    "arg" => {:arg, [1]},
    "atomic_ref" => {:atomic_ref, [1]},
    "combinations" => {:combinations, [1]},
    "context" => {:context, [1]},
    "ref" => {:ref, [1, 2]},
    "tenant" => {:tenant, [0]}
  }

  @invalid_pin "expected a static literal, Ash template call, named implementation, or supported Ash.Query builder after '^'"

  @ash_macros ~w(expr calc where or_where)
  @query_hooks %{
    before_transaction: {2..3, 1},
    around_transaction: {2..3, 2},
    after_transaction: {2..3, 2},
    before_action: {2..3, 1},
    after_action: {2..2, 2},
    authorize_results: {2..2, 2}
  }
  @query_calls %{
    "new" => {:new, 1..2, "resource_or_query, optional_options"},
    "build" => {:build, 2..3, "resource_or_query, optional_domain, options"},
    "for_read" =>
      {:for_read, 2..4, "resource_or_query, action, optional_inputs, optional_options"},
    "filter" => {:filter, 2..2, "resource_or_query, filter"},
    "combination_of" => {:combination_of, 2..2, "resource_or_query, combinations"},
    "filter_input" => {:filter_input, 2..3, "resource_or_query, filter, optional_options"},
    "sort" => {:sort, 2..3, "resource_or_query, sort, optional_options"},
    "sort_input" => {:sort_input, 2..3, "resource_or_query, sort, optional_options"},
    "distinct" => {:distinct, 2..2, "resource_or_query, fields"},
    "default_sort" => {:default_sort, 2..3, "resource_or_query, sort, optional_options"},
    "distinct_sort" => {:distinct_sort, 2..3, "resource_or_query, sort, optional_options"},
    "limit" => {:limit, 2..2, "resource_or_query, limit"},
    "offset" => {:offset, 2..2, "resource_or_query, offset"},
    "page" => {:page, 2..2, "resource_or_query, page_options"},
    "timeout" => {:timeout, 2..2, "resource_or_query, timeout"},
    "lock" => {:lock, 2..2, "resource_or_query, lock_type"},
    "unset" => {:unset, 2..2, "resource_or_query, key_or_keys"},
    "load" => {:load, 2..3, "resource_or_query, loads, optional_options"},
    "load_calculation_as" =>
      {:load_calculation_as, 3..5,
       "resource_or_query, calculation, name, optional_arguments, optional_options"},
    "unload" => {:unload, 2..2, "resource_or_query, loads"},
    "load_through" => {:load_through, 4..4, "query, kind, field, loads"},
    "select" => {:select, 2..3, "resource_or_query, fields, optional_options"},
    "deselect" => {:deselect, 2..2, "resource_or_query, fields"},
    "ensure_selected" => {:ensure_selected, 2..2, "resource_or_query, fields"},
    "aggregate" => {:aggregate, 4..5, "resource_or_query, name, kind, target, optional_options"},
    "calculate" =>
      {:calculate, 4..8,
       "resource_or_query, name, type, calculation, optional_arguments, optional_constraints, optional_context, optional_options"},
    "set_argument" => {:set_argument, 3..3, "resource_or_query, argument, value"},
    "set_arguments" => {:set_arguments, 2..2, "resource_or_query, arguments"},
    "delete_argument" => {:delete_argument, 2..2, "resource_or_query, argument_or_arguments"},
    "set_context" => {:set_context, 2..2, "resource_or_query, context"},
    "put_context" => {:put_context, 3..3, "resource_or_query, key, value"},
    "set_domain" => {:set_domain, 2..2, "resource_or_query, domain"},
    "set_tenant" => {:set_tenant, 2..2, "resource_or_query, tenant"},
    "as_of" => {:as_of, 2..2, "resource_or_query, time"}
  }
  @query_calls Map.merge(
                 @query_calls,
                 Map.new(@query_hooks, fn {function, {arities, _callback_arity}} ->
                   signature =
                     if 3 in arities,
                       do: "resource_or_query, callback, optional_options",
                       else: "resource_or_query, callback"

                   {Atom.to_string(function), {function, arities, signature}}
                 end)
               )
  @combination_calls Map.new(~w(base union union_all except intersect)a, fn function ->
                       {"Ash.Query.Combination." <> Atom.to_string(function), function}
                     end)
  @query_stages Enum.map(Map.keys(@query_calls), &("Ash.Query." <> &1))
  @query_functions Enum.map(Map.values(@query_calls), &elem(&1, 0))

  def query_stage?(name), do: name in @query_stages
  def query_function?(name), do: name in @query_functions
  def query_call(name), do: Map.fetch(@query_calls, name)
  def combination_call(name), do: Map.fetch(@combination_calls, name)

  def query_hook_arity(function) do
    case Map.get(@query_hooks, function) do
      {_arities, arity} -> arity
      nil -> nil
    end
  end

  defp call_name("Ash.Expr." <> name)
       when name in @ash_macros or is_map_key(@template_calls, name),
       do: name

  defp call_name(name), do: name

  def resolve_call(name, arguments) do
    name =
      case name do
        "Elixir." <> <<initial, rest::binary>> when initial in ?A..?Z ->
          <<initial, rest::binary>>

        name ->
          name
      end

    normalize_call(call_name(name), arguments)
  end

  def parse_call!(name, tokens, file, line) do
    {arguments, rest} = arguments(tokens, ")", file, line)

    query_filter_block(name, arguments, rest, file) ||
      {normalize_call(name, arguments), rest}
  end

  # A query filter block takes one expression, like a parenthesized filter.
  def query_filter_block(<<initial, _::binary>> = name, arguments, tokens, file)
      when initial in ?A..?Z do
    if String.ends_with?(name, ".filter") do
      case skip_lines(tokens) do
        [{"do", position} | body] ->
          {{:call, _, [filter]}, rest} = parse_block!(body, file, position)
          {{:call, name, arguments ++ [filter]}, rest}

        _ ->
          nil
      end
    end
  end

  def query_filter_block(_name, _arguments, _tokens, _file), do: nil

  @bare_argument_boundaries ~w| ( ) ] } : ; , do end else -> => .. // not |

  def parse_bare_call([{name, line} = callee | [{next, _} | _] = operands], file)
      when is_binary(name) and
             name not in ["true", "false", "nil", "do", "end", "else", "__MODULE__"] and
             next != :end_line and next not in @bare_argument_boundaries do
    if Identifier.path?(name) and Identifier.field?(List.last(String.split(name, "."))) and
         bare_argument_start?(callee, operands) do
      {arguments, rest} = bare_arguments(operands, file, line, [])
      {normalize_call(name, arguments), rest}
    end
  end

  def parse_bare_call(_tokens, _file), do: nil

  defp bare_argument_start?(callee, [{"[", _} = opener | _]),
    do: not Parser.adjacent?(callee, opener)

  defp bare_argument_start?(_callee, [{token, _} | _]), do: not is_map_key(@operators, token)

  defp bare_arguments(tokens, file, line, arguments) do
    {value, rest} = argument(tokens, file, line)

    case skip_lines(rest) do
      [{",", _} | rest] -> bare_arguments(skip_lines(rest), file, line, [value | arguments])
      _ -> {Enum.reverse([value | arguments]), rest}
    end
  end

  defp normalize_call(name, arguments) do
    name = String.normalize(name, :nfc)

    arguments =
      case {name, arguments} do
        {"expr", [{:list, options}]} -> expr_arguments(options, arguments)
        {"expr", _} -> expr_arguments(arguments, arguments)
        {"if", [condition, {:list, options}]} -> [condition | if_list_arguments(options)]
        {"if", _} -> conditional_keywords(arguments)
        _ -> arguments
      end

    {:call, name, arguments}
  end

  defp expr_arguments(options, original) do
    case conditional_keywords(options) do
      [{:option, "do", body}] -> [body]
      _ -> original
    end
  end

  defp if_list_arguments(entries) do
    options = conditional_keywords(entries)

    if Enum.all?(options, &match?({:option, _, _}, &1)) &&
         Enum.any?(options, &match?({:option, "do", _}, &1)),
       do: options,
       else: [{:list, entries}]
  end

  defp conditional_keywords(arguments) do
    Enum.map(arguments, fn
      {:option, {kind, key}, value}
      when kind in [:symbol, :string] and key in ["do", "else"] ->
        {:option, key, value}

      argument ->
        argument
    end)
  end

  def expr_spelling?("expr"), do: true

  def expr_spelling?(<<initial, _::binary>> = name) when initial in ?A..?Z,
    do: String.ends_with?(name, ".expr")

  def expr_spelling?(_), do: false

  def parse_inline!(tokens, file, position, spelling \\ "expr") do
    case skip_lines(tokens) do
      [{closer, _} = token | _] when closer in ["end", ")", "]", "}", ";", ","] ->
        Parser.error!(file, token, "expected an expression")

      [] ->
        Parser.error!(file, position, "expected an expression")

      tokens ->
        {body, rest} = expression_with_boundary(tokens, file, position, 1)
        {normalize_call(spelling, [body]), rest}
    end
  end

  def parse_block!(tokens, file, position, spelling \\ "expr") do
    {body, rest} = expression(tokens, file, position, 1)

    case rest do
      [{"end", _} | rest] -> {normalize_call(spelling, [body]), rest}
      [unexpected | _] -> Parser.error!(file, unexpected, "expected 'end' after expression")
      [] -> Parser.error!(file, position, "expected 'end' after expression")
    end
  end

  def emit(expression, node, bindings), do: emit(expression, {node, bindings})

  defp emit({:native_template, _literal, parts}, context), do: emit({:template, parts}, context)

  defp emit({:template, []}, _context), do: ""

  defp emit({:template, parts}, context) do
    parts
    |> Enum.map(fn
      {:text, text} -> text
      {:expression, expression} -> call(:type, [emit(expression, context), :string])
    end)
    |> List.foldr(nil, fn
      part, nil -> part
      part, rest -> call(:<>, [part, rest])
    end)
  end

  defp emit({:constant_expression, value}, {node, bindings}),
    do: call(:^, [Declarations.emit_static_value(value, node, bindings)])

  defp emit({:unresolved_pin, _value, file, {line, _column}}, _context),
    do: raise(CompileError, file: file, line: line, description: @invalid_pin)

  defp emit({:pin, value}, {node, bindings}) do
    call(:^, [Declarations.emit_static_value(value, node, bindings)])
  end

  defp emit({:query_pin, query}, {node, bindings}) do
    call(:^, [Declarations.emit_static_value(query, node, bindings)])
  end

  defp emit({:grouped_not, operand}, context), do: emit({:unary, :not, operand}, context)

  defp emit({:unary, operator, operand}, context),
    do: call(operator, [emit(operand, context)])

  defp emit({:operator, :|>, left, {:call, "call", [{kind, _} = target | arguments]}}, context)
       when kind in [:symbol, :quoted_call_target],
       do: emit_explicit_call(target, [left | arguments], context)

  defp emit({:operator, :|>, left, {:call, name, arguments}}, context),
    do: emit({:call, name, [left | arguments]}, context)

  defp emit({:operator, :|>, _, _}, {node, _}),
    do: error!(node, "expected a function call after '|>'")

  defp emit({:operator, :in, {:grouped_not, operand}, right}, context),
    do: emit({:operator, :in, {:unary, :not, operand}, right}, context)

  defp emit({:operator, :in, {:unary, :not, _} = left, right}, context) do
    # Macro.to_string/1 otherwise renders this as `not left in right`.
    call(:in, [{:__block__, [], [emit(left, context)]}, emit(right, context)])
  end

  defp emit({:integer_range, [first, last]}, context),
    do: call(:.., [emit(first, context), emit(last, context)])

  defp emit({:integer_range, [first, last, step]}, context),
    do: call(:..//, [emit(first, context), emit(last, context), emit(step, context)])

  defp emit({:operator, operator, left, right}, context) do
    call(operator, [emit(left, context), emit(right, context)])
  end

  defp emit({:call, "call", [{kind, _} = target | arguments]}, context)
       when kind in [:symbol, :quoted_call_target],
       do: emit_explicit_call(target, arguments, context)

  defp emit({:call, "call", _}, {node, _}),
    do: error!(node, "expected call(:name, ...) with an Ash expression name")

  defp emit({:call, "if", [condition | arguments]}, context) do
    # Ash recognizes the keyword form by its leading :do entry.
    {body, remaining} = Enum.split_with(arguments, &match?({:option, "do", _}, &1))
    emit_ash_call("if", [condition | body ++ remaining], context)
  end

  defp emit({:call, "cond", [_ | _] = branches}, {node, _} = context) do
    clauses =
      Enum.map(branches, fn
        {:entry, condition, result} ->
          {:->, [], [[emit(condition, context)], emit(result, context)]}

        _ ->
          error!(node, "expected a cond branch in the form condition => result")
      end)

    call(:cond, [[do: clauses]])
  end

  defp emit({:call, "cond", []}, {node, _}), do: error!(node, "expected at least one cond branch")

  defp emit({:call, "struct", [{:reference, name}, {:map, _} = fields]}, {node, _} = context),
    do: Literal.struct!(Enum.join(name, "."), emit(fields, context), node)

  defp emit({:call, "struct", _}, {node, _}),
    do: error!(node, "expected struct(ModuleName, %{fields})")

  defp emit({:call, "implementation", [argument]}, {node, bindings}) do
    call(:^, [binding!(argument, node, bindings)])
  end

  defp emit({:call, "implementation", _}, {node, _}),
    do: error!(node, "expected implementation(name) with one binding name")

  defp emit({:call, name, arguments}, {node, bindings}) when Literal.is_constructor(name),
    do: call(:^, [emit_literal!(name, arguments, node, bindings)])

  defp emit({:call, name, args}, context) when is_map_key(@template_calls, name),
    do: call(:^, [template_call!(name, args, context)])

  defp emit(
         {:call, "lazy", [{:call, "implementation", [argument]}]},
         {node, bindings}
       ) do
    {name, implementation} = resolve_binding!(argument, node, bindings)

    if !expression_binding?(:lazy, implementation) do
      error!(
        node,
        "lazy implementation '#{name}' requires a remote capture of arity 0 or an MFA"
      )
    end

    mfa =
      if is_function(implementation) do
        info = Function.info(implementation)
        {info[:module], info[:name], []}
      else
        implementation
      end

    call(:lazy, [escape_binding!(mfa, name, node)])
  end

  defp emit({:call, "lazy", [{:tuple, [_, _, _]} = mfa]}, {node, bindings}) do
    if !static_pin_value?(mfa) do
      error!(node, "lazy requires a static MFA; use implementation(name) for host values")
    end

    call(:lazy, [Declarations.emit_static_value(mfa, node, bindings)])
  end

  defp emit(
         {:call, "fragment", [{:call, "implementation", [argument]} | args]},
         {node, bindings} = context
       ) do
    {name, implementation} = resolve_binding!(argument, node, bindings)

    if !expression_binding?(:fragment, implementation) do
      error!(node, "fragment implementation '#{name}' requires a string, remote capture, or MFA")
    end

    arguments = emit_arguments(args, context)
    arity = length(arguments)

    if is_function(implementation) and not is_function(implementation, arity) do
      {:arity, bound_arity} = Function.info(implementation, :arity)

      error!(
        node,
        "fragment implementation '#{name}' has arity #{bound_arity}, got #{arity} arguments"
      )
    end

    call(:fragment, [escape_binding!(implementation, name, node) | arguments])
  end

  defp emit({:call, name, args}, context), do: emit_ash_call(name, args, context)

  defp emit({:access, value, key}, context) do
    arguments = [emit(value, context), emit(key, context)]

    case arguments do
      # A template used as the entire key may resolve to a key or a path at runtime.
      [_, {:^, _, [{{:., _, [Ash.Expr, _]}, _, _}]}] -> call(:get_path, arguments)
      _ -> {{:., [], [Access, :get]}, [], arguments}
    end
  end

  defp emit({:list, values}, context), do: Enum.map(values, &emit(&1, context))
  defp emit({:tuple, [left, right]}, context), do: {emit(left, context), emit(right, context)}

  defp emit({:tuple, values}, context), do: {:{}, [], Enum.map(values, &emit(&1, context))}

  defp emit({:map, entries}, context),
    do: {:%{}, [], Enum.map(entries, &emit(&1, context))}

  defp emit({:option, {kind, key}, value}, context) when kind in [:symbol, :string],
    do: {String.to_atom(key), emit(value, context)}

  defp emit({:option, key, value}, context), do: {String.to_atom(key), emit(value, context)}
  defp emit({:entry, key, value}, context), do: {emit(key, context), emit(value, context)}
  # Ash treats binary syntax inside expressions as string concatenation.
  defp emit({:bitstring, _} = bitstring, _context),
    do: call(:^, [Literal.emit_bitstring(bitstring)])

  defp emit({:regex_sigil, _, _, _} = sigil, _context), do: Literal.emit_regex_sigil(sigil)

  defp emit({:capture, _, _, _} = capture, {node, _bindings}),
    do: Literal.emit_capture(capture, node)

  defp emit({:literal, value}, _), do: Macro.escape(value)
  defp emit({:symbol, name}, _), do: String.to_atom(name)

  defp emit({:reference, [scope | path]}, {node, _}) when scope in ["actor", "arg", "context"] do
    case {scope, path} do
      {"arg", [name]} ->
        pinned(:arg, [name!(node, name)])

      {scope, [_ | _] = path} when scope in ["actor", "context"] ->
        parts = Enum.map(path, &name!(node, &1))
        argument = if length(parts) == 1, do: hd(parts), else: parts
        function = if scope == "actor", do: :actor, else: :context
        pinned(function, [argument])

      _ ->
        error!(node, "expected a #{scope} reference in the form #{scope}.field")
    end
  end

  defp emit({:reference, [<<initial, _::binary>> | _] = path}, {node, _}) when initial in ?A..?Z,
    do: Ash.SparkFile.module!(node, Enum.join(path, "."))

  defp emit({:reference, path}, {node, _}), do: reference(path, node)

  defp emit_explicit_call({:symbol, name}, arguments, context),
    do: emit_ash_call(name, arguments, context)

  defp emit_explicit_call({:quoted_call_target, name}, arguments, context) do
    if Identifier.field?(name) do
      emit_ash_call(name, arguments, context)
    else
      name = String.to_atom(name)
      args = emit_arguments(arguments, context)

      call(:^, [
        quote do
          require Ash.Expr
          %Ash.Query.Call{name: unquote(name), args: Ash.Expr.expr(unquote(args))}
        end
      ])
    end
  end

  defp emit_ash_call(name, args, {node, _} = context) do
    {path, [function]} = name |> String.split(".") |> Enum.split(-1)

    if !Enum.all?([function | path], &Identifier.field?/1) do
      error!(node, "expected an Ash expression or relationship call, got '#{name}'")
    end

    function = String.to_atom(function)
    args = emit_arguments(args, context)

    case path do
      [] -> call(function, args)
      [_ | _] -> {{:., [], [reference(path, node), function]}, [], args}
    end
  end

  defp reference([field | path], node) do
    Enum.reduce(path, {name!(node, field), [], nil}, fn field, parent ->
      {{:., [], [parent, name!(node, field)]}, [no_parens: true], []}
    end)
  end

  defp pinned(function, arguments), do: call(:^, [template_call(function, arguments)])

  defp template_call(function, arguments), do: {{:., [], [Ash.Expr, function]}, [], arguments}

  defp template_call!(name, args, {node, _} = context) do
    {function, arities} = Map.fetch!(@template_calls, name)

    if length(args) not in arities, do: error!(node, "invalid number of arguments to '#{name}'")

    arguments = template_arguments!(function, Enum.map(args, &Literal.argument_value/1), context)
    template_call(function, arguments)
  end

  defp template_arguments!(:ref, [{:list, path}, name], context),
    do: [Enum.map(path, &reference_path_key!(&1, context)), template_value!(name, :ref, context)]

  defp template_arguments!(function, arguments, context),
    do: Enum.map(arguments, &template_value!(&1, function, context))

  defp reference_path_key!({:call, name, args}, context)
       when name in ["actor", "arg", "context", "tenant"],
       do: template_call!(name, args, context)

  defp reference_path_key!(value, context), do: template_value!(value, :ref, context)

  defp template_value!({:symbol, name}, _function, _context), do: String.to_atom(name)

  defp template_value!({:literal, key}, function, _context)
       when is_binary(key) and function in [:actor, :context, :arg],
       do: key

  defp template_value!({:list, values}, function, context) when function in [:actor, :context],
    do: Enum.map(values, &template_path_key!(&1, function, context))

  defp template_value!({:list, values}, function, context),
    do: Enum.map(values, &template_value!(&1, function, context))

  defp template_value!({:literal, values}, function, _context)
       when is_list(values) and function in [:actor, :context],
       do: Macro.escape(values)

  defp template_value!({:literal, values}, function, context) when is_list(values) do
    Enum.map(values, fn
      value when is_atom(value) -> value
      value -> template_value!({:literal, value}, function, context)
    end)
  end

  defp template_value!({:call, "implementation", [argument]}, _function, {node, bindings}),
    do: binding!(argument, node, bindings)

  defp template_value!(value, :context, context),
    do: template_path_key!(value, :context, context)

  defp template_value!(_, function, {node, _}),
    do: error!(node, "invalid key or path for template '#{function}'")

  defp template_path_key!({:call, "implementation", [_]} = value, function, context),
    do: template_value!(value, function, context)

  defp template_path_key!(value, function, {node, _} = context) do
    cond do
      static_pin_value?(value) -> Declarations.emit_static_value(value, node)
      match?({:list, _}, value) -> template_value!(value, function, context)
      true -> error!(node, "invalid key or path for template '#{function}'")
    end
  end

  defp emit_arguments(arguments, {node, _} = context) do
    {positional, options} =
      Enum.split_while(arguments, fn value -> !match?({:option, _, _}, value) end)

    positional =
      Enum.map(positional, fn
        {:entry, _, _} -> error!(node, "'=>' here requires cond(...) or a map")
        value -> emit(value, context)
      end)

    if options == [] do
      positional
    else
      options =
        Enum.map(options, fn
          {:option, key, _} = entry when is_binary(key) -> emit(entry, context)
          {:option, {kind, _}, _} = entry when kind in [:symbol, :string] -> emit(entry, context)
          _ -> error!(node, "expected a named option")
        end)

      positional ++ [options]
    end
  end

  @doc false
  def emit_literal!(name, arguments, node, bindings) do
    Literal.emit!(name, literal_binding_values(arguments, node, bindings), node)
  end

  defp literal_binding_values({:call, "implementation", [argument]}, node, bindings) do
    {_name, value} = resolve_binding!(argument, node, bindings)
    {:literal, value}
  end

  defp literal_binding_values({:literal, _} = value, _node, _bindings), do: value

  defp literal_binding_values(values, node, bindings) when is_list(values),
    do: Enum.map(values, &literal_binding_values(&1, node, bindings))

  defp literal_binding_values(tuple, node, bindings) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> literal_binding_values(node, bindings) |> List.to_tuple()

  defp literal_binding_values(value, _node, _bindings), do: value

  @doc false
  def expression_binding?(:fragment, value) when is_binary(value), do: true

  def expression_binding?(kind, {module, function, args})
      when kind in [:fragment, :lazy] and is_atom(module) and is_atom(function) and is_list(args),
      do: true

  def expression_binding?(:fragment, value) when is_function(value),
    do: Function.info(value, :type) == {:type, :external}

  def expression_binding?(:lazy, value) when is_function(value, 0),
    do: Function.info(value, :type) == {:type, :external}

  def expression_binding?(_, _), do: false

  @doc false
  def binding!(argument, node, bindings) do
    {name, implementation} = resolve_binding!(argument, node, bindings)
    escape_binding!(implementation, name, node)
  end

  defp resolve_binding!(argument, node, bindings) do
    name =
      case argument do
        {:reference, [name]} ->
          name

        {kind, name}
        when kind in [:literal, :symbol] and is_binary(name) and byte_size(name) > 0 ->
          name

        _ ->
          error!(node, "expected a binding name as an identifier, string, or symbol")
      end

    case Map.fetch(bindings, name) do
      {:ok, implementation} ->
        {name, implementation}

      :error ->
        error!(node, "no implementation bound for '#{name}'")
    end
  end

  defp escape_binding!(implementation, name, node) do
    Macro.escape(implementation)
  rescue
    ArgumentError ->
      error!(
        node,
        "implementation '#{name}' cannot be emitted into Elixir source. Use a module, MFA, or remote function capture supported by the Ash option"
      )
  end

  defp arguments(tokens, close, file, line) do
    case skip_lines(tokens) do
      [{^close, _} | rest] -> {[], rest}
      tokens -> argument_list(tokens, close, file, line, [])
    end
  end

  defp argument_list([{close, _} | rest], close, _file, _line, arguments),
    do: {Enum.reverse(arguments), rest}

  defp argument_list(tokens, close, file, line, arguments) do
    {argument, rest} = argument(tokens, file, line)
    arguments = [argument | arguments]

    case skip_lines(rest) do
      [{^close, _} | rest] -> {Enum.reverse(arguments), rest}
      [{",", _} | rest] -> argument_list(skip_lines(rest), close, file, line, arguments)
      [unexpected | _] -> Parser.error!(file, unexpected, "expected ',' or '#{close}'")
      [] -> Parser.error!(file, line, "expected '#{close}'")
    end
  end

  defp argument([{"\"" <> _ = key, key_line}, {":", _} | rest], file, line) do
    key = Parser.quoted_key!(key, file, key_line)
    {value, rest} = expression_with_boundary(rest, file, line, 1)
    {{:option, key, value}, rest}
  end

  defp argument([{"'" <> _ = token, key_line}, {":", _} | rest], file, line) do
    key = Parser.symbol_key!(token, file, key_line)
    {value, rest} = expression_with_boundary(rest, file, line, 1)
    {{:option, key, value}, rest}
  end

  defp argument([{":" <> _ = token, key_line}, {":", _} | rest], file, line) when token != ":" do
    key = Parser.symbol_key!(token, file, key_line)
    {value, rest} = expression_with_boundary(rest, file, line, 1)
    {{:option, key, value}, rest}
  end

  defp argument([{key, _}, {":", _} | rest], file, line) when is_binary(key) do
    if !Identifier.name?(key), do: Parser.error!(file, line, "expected an option name")
    {value, rest} = expression_with_boundary(rest, file, line, 1)
    {{:option, String.normalize(key, :nfc), value}, rest}
  end

  defp argument(tokens, file, line), do: expression_argument(tokens, file, line)

  defp expression_argument(tokens, file, line) do
    {left, rest} = expression_with_boundary(tokens, file, line, 1)

    case skip_lines(rest) do
      [{"=>", _} | rest] ->
        {right, rest} = expression_with_boundary(rest, file, line, 1)
        {{:entry, left, right}, rest}

      _ ->
        {left, rest}
    end
  end

  defp expression(tokens, file, line, minimum) do
    {left, rest} = expression_with_boundary(tokens, file, line, minimum)
    {left, skip_lines(rest)}
  end

  defp expression_with_boundary(tokens, file, line, minimum) do
    {left, rest} = term(skip_lines(tokens), file, line)
    {left, rest} = access(left, rest, file)
    operators(left, rest, file, line, minimum)
  end

  defp access(left, tokens, file) do
    case skip_lines(tokens) do
      [{"[", line} | rest] ->
        {key, rest} = expression(rest, file, line, 1)

        case rest do
          [{"]", _} | rest] -> access({:access, left, key}, rest, file)
          _ -> Parser.error!(file, line, "expected ']' to close the field access")
        end

      _ ->
        {left, tokens}
    end
  end

  defp operators(left, [{:end_line, _} | _] = tokens, file, line, minimum) do
    tail = skip_lines(tokens)

    case operators(left, tail, file, line, minimum) do
      {^left, ^tail} -> {left, tokens}
      result -> result
    end
  end

  defp operators(left, [{"not", _} | rest] = tokens, file, line, minimum)
       when minimum <= @membership_precedence do
    case skip_lines(rest) do
      [{"in", _} | rest] ->
        {right, rest} = expression_with_boundary(rest, file, line, @membership_precedence + 1)
        operators({:unary, :not, {:operator, :in, left, right}}, rest, file, line, minimum)

      _ ->
        {left, tokens}
    end
  end

  defp operators(first, [{"..", _} | rest], file, line, minimum)
       when minimum <= @range_precedence do
    {last, rest} = expression_with_boundary(rest, file, line, @range_precedence)

    {parts, rest} =
      case skip_lines(rest) do
        [{"//", _} | rest] ->
          {step, rest} = expression_with_boundary(rest, file, line, @range_precedence)
          {[first, last, step], rest}

        _ ->
          {[first, last], rest}
      end

    operators({:integer_range, parts}, rest, file, line, minimum)
  end

  defp operators(left, [{operator, _} | rest] = tokens, file, line, minimum) do
    case @operators[operator] do
      {precedence, operator} when precedence >= minimum ->
        minimum_right = if operator == :<>, do: precedence, else: precedence + 1
        {right, rest} = expression_with_boundary(rest, file, line, minimum_right)
        operators(infix(operator, left, right), rest, file, line, minimum)

      _ ->
        {left, tokens}
    end
  end

  defp operators(left, [], _file, _line, _minimum), do: {left, []}

  # Native Elixir carries an unparenthesized negation across a following `in`.
  # Unlike `in`, the two-word `not in` negates only the membership it introduces.
  defp infix(:in, {:unary, :not, operand}, right),
    do: {:unary, :not, {:operator, :in, operand, right}}

  defp infix(:|>, left, {:call, name, arguments}) when name in @query_stages,
    do: {:call, name, [left | arguments]}

  defp infix(operator, left, right), do: {:operator, operator, left, right}

  defp term([{"'" <> _ = token, position} | rest], file, _),
    do: {Literal.charlist!(token, file, position), rest}

  defp term([{"?" <> _ = token, position} | rest], file, _),
    do: {{:literal, Literal.character!(token, file, position)}, rest}

  defp term([{<<"~", kind, _::binary>> = token, position} | rest], file, _)
       when Literal.is_static_sigil(kind),
       do: {Literal.static_sigil!(token, file, position), rest}

  defp term([{"<<", position} | rest], file, _), do: Parser.bitstring!(rest, file, position)
  defp term([{"&", position} | rest], file, _), do: Parser.capture!(rest, file, position)

  defp term([{"[", line} | rest], file, _) do
    {values, rest} = arguments(rest, "]", file, line)
    {{:list, values}, rest}
  end

  defp term([{"{", line} | rest], file, _) do
    {values, rest} = arguments(rest, "}", file, line)
    {Parser.tuple_value!(values, file, line), rest}
  end

  defp term([{"%", line}, {"{", _} | rest], file, _), do: map(rest, file, line)

  defp term([{"%", line}, {module, position}, {"{", _} | rest], file, _)
       when is_binary(module) do
    name = reference_value(module)

    case name do
      {:local_module_reference, _} ->
        :ok

      {:reference, [<<initial, _::binary>> | _]} when initial in ?A..?Z ->
        :ok

      _ ->
        Parser.error!(file, {module, position}, "expected a struct module name")
    end

    {fields, rest} = map(rest, file, line)
    {{:call, "struct", [name, fields]}, rest}
  end

  defp term([{"(", line} | rest], file, _),
    do: parenthesized(skip_lines(rest), file, line)

  defp term([{":" <> _ = name, line}, {"(", _} | rest], file, _)
       when Literal.is_constructor(name),
       do: parse_call!(name, rest, file, line)

  defp term([{":" <> _ = symbol, line} | rest], file, _) when symbol != ":",
    do: {Parser.symbol!(symbol, file, line), rest}

  defp term([{~s|f"|, location} | _], file, _),
    do: Parser.error!(file, location, "unclosed string template or interpolation")

  defp term([{~s|f"| <> _ = template, location} | rest], file, _) do
    parts = template |> Parser.template_parts!(file, location) |> template_expressions!(file)
    {{:template, parts}, rest}
  end

  defp term([{~s|"""| <> _ = string, line} | rest], file, _) do
    if parts = Parser.heredoc_template_parts!(string, file, line) do
      {{:template, template_expressions!(parts, file)}, rest}
    else
      {{:literal, Parser.string!(string, file, line)}, rest}
    end
  end

  defp term([{~s|"| <> _ = string, line} | rest], file, _) do
    literal = {:literal, Parser.string!(string, file, line)}

    parts = if String.contains?(string, ~S|#{|), do: Parser.template_parts!(string, file, line)

    if parts && Enum.any?(parts, &match?({:code, _, _}, &1)) do
      {{:native_template, literal, template_expressions!(parts, file)}, rest}
    else
      {literal, rest}
    end
  end

  defp term([{"^", _}, {name, position}, {"(", _} | rest], file, _)
       when is_map_key(@template_calls, name) or name == "implementation",
       do: parse_call!(name, rest, file, position)

  defp term(
         [{"^", position}, {<<initial, _::binary>> = name, call_position}, {"(", _} | rest],
         file,
         _
       )
       when initial in ?A..?Z and not Literal.is_constructor(name) do
    {call, rest} = parse_call!(name, rest, file, call_position)
    {normalize_pin(call, file, position), rest}
  end

  defp term([{"^", _}, {"@", position} | rest], file, _),
    do: Parser.constant_reference!(rest, file, position, :expression)

  defp term([{"@", position} | rest], file, _),
    do: Parser.constant_reference!(rest, file, position, :expression)

  defp term([{"^", position} | rest], file, _) do
    {value, rest} = term(skip_lines(rest), file, position)
    {value, rest} = access(value, rest, file)

    {normalize_pin(value, file, position), rest}
  end

  defp term([{operator, _} | rest], file, line) when operator in ["not", "-"] do
    {operand, rest} = term(skip_lines(rest), file, line)
    {operand, rest} = access(operand, rest, file)

    case {operator, operand} do
      {"-", {:literal, value}} when is_number(value) -> {{:literal, -value}, rest}
      {"-", operand} -> {{:unary, :-, operand}, rest}
      {"not", operand} -> {{:unary, :not, operand}, rest}
    end
  end

  defp term([{value, _} | rest], _file, _) when value in ["true", "false", "nil"],
    do: {{:literal, String.to_existing_atom(value)}, rest}

  defp term([{"call", line}, {"(", _} | rest], file, _) do
    tokens = skip_lines(rest)

    case {tokens, parse_call!("call", tokens, file, line)} do
      {[{<<":", quote, _::binary>>, _} | _], {{:call, "call", [{:symbol, name} | args]}, rest}}
      when quote in [?", ?'] ->
        {{:call, "call", [{:quoted_call_target, name} | args]}, rest}

      {_, parsed} ->
        parsed
    end
  end

  defp term([{"cond", line} | rest], file, _) do
    tokens = skip_lines(rest)

    cond_keyword_body(tokens, file, line) ||
      case tokens do
        [{"do", _} | tokens] -> cond_block(skip_lines(tokens), "end", file, line, [])
        [{"(", _} | tokens] -> parse_call!("cond", tokens, file, line)
        _ -> {{:reference, ["cond"]}, rest}
      end
  end

  defp term([{"if", {line, column} = position}, {"(", {line, open}} | tokens], file, _)
       when open == column + 2 do
    {{:call, "if", args} = call, rest} = parse_call!("if", tokens, file, position)

    case skip_lines(rest) do
      [{"do", _} | tokens] -> if_block(args, tokens, file, position)
      _ -> {call, rest}
    end
  end

  defp term([{"if", line} | tokens], file, _) do
    case if_condition(tokens, file, line) do
      {condition, [{"do", _} | rest]} ->
        if_block([condition], rest, file, line)

      {condition, [{",", _} | rest]} ->
        case if_keyword_options(skip_lines(rest), file, line) do
          {[], _rest} ->
            {{:reference, ["if"]}, tokens}

          {options, rest} ->
            {{:call, "if", [condition | options]}, rest}
        end

      _ ->
        case tokens do
          [{"(", _} | rest] -> parse_call!("if", rest, file, line)
          _ -> {{:reference, ["if"]}, tokens}
        end
    end
  end

  defp term([{name, line}, {"(", _} | rest], file, _) do
    if !Identifier.path?(name), do: Parser.error!(file, line, "expected a function name")
    parse_call!(name, rest, file, line)
  end

  defp term([{value, _} = token | rest] = tokens, file, _) when is_binary(value) do
    case Parser.number(value) do
      {:ok, number} ->
        {{:literal, number}, rest}

      :error ->
        if Identifier.path?(value) do
          reference_term(tokens, file)
        else
          Parser.error!(file, token, "expected an expression, got #{inspect(value)}")
        end
    end
  end

  defp term(_, file, line), do: Parser.error!(file, line, "expected an expression")

  defp template_expressions!(parts, file) do
    Enum.map(parts, fn
      {:text, _} = part ->
        part

      {:code, code, position} ->
        case expression(Parser.expression_tokens(code, position), file, position, 1) do
          {value, []} ->
            {:expression, value}

          {_, [{_, unexpected} | _]} ->
            Parser.error!(file, unexpected, "expected one expression in interpolation")
        end
    end)
  end

  defp reference_term([{name, position} | rest] = tokens, file) do
    case expr_spelling?(name) && skip_lines(rest) do
      [{"do", _}, {":", _} | body] ->
        parse_inline!(body, file, position, name)

      [{"do", _} | body] ->
        parse_block!(body, file, position, name)

      _ ->
        query_filter_block(name, [], rest, file) ||
          parse_bare_call(tokens, file) ||
          {reference_value(name), rest}
    end
  end

  def resolve_pin({:call, name, _} = query, _file, _position) when name in @query_stages,
    do: {:query_pin, query}

  def resolve_pin(value, file, position), do: normalize_pin(value, file, position)

  defp normalize_pin({:call, name, _} = call, _file, _position)
       when is_map_key(@template_calls, name),
       do: call

  defp normalize_pin(value, file, position) do
    if static_pin_value?(value), do: {:pin, value}, else: {:unresolved_pin, value, file, position}
  end

  def invalid_pin!(file, position), do: Parser.error!(file, {"^", position}, @invalid_pin)

  defp reference_value(value) do
    case Parser.local_module_suffix(value) do
      nil -> {:reference, value |> String.normalize(:nfc) |> String.split(".")}
      name -> {:local_module_reference, name}
    end
  end

  defp map(tokens, file, line) do
    {values, rest} = arguments(tokens, "}", file, line)

    if !Enum.all?(values, &(match?({:option, _, _}, &1) or match?({:entry, _, _}, &1))),
      do: Parser.error!(file, line, "expected named entries in the map")

    {{:map, values}, rest}
  end

  defp static_pin_value?({kind, _value}) when kind in [:literal, :symbol, :bitstring], do: true
  defp static_pin_value?({:regex_sigil, _, _, _}), do: true
  defp static_pin_value?({:capture, _, _, _}), do: true
  defp static_pin_value?({:constant_reference, _, _, _}), do: true
  defp static_pin_value?({:reference, ["__MODULE__"]}), do: true
  defp static_pin_value?({:local_module_reference, _name}), do: true

  defp static_pin_value?({:reference, [<<initial, _::binary>> | _]}) when initial in ?A..?Z,
    do: true

  defp static_pin_value?({kind, values}) when kind in [:list, :tuple, :map],
    do: Enum.all?(values, &static_pin_value?/1)

  defp static_pin_value?({:integer_range, parts}),
    do: Enum.all?(parts, &match?({:literal, value} when is_integer(value), &1))

  defp static_pin_value?({:option, _key, value}), do: static_pin_value?(value)

  defp static_pin_value?({:entry, key, value}),
    do: static_pin_value?(key) and static_pin_value?(value)

  defp static_pin_value?({:call, "implementation", [_]}), do: true

  defp static_pin_value?({:call, "struct", [module, {:map, _} = fields]}),
    do: static_pin_value?(module) and static_pin_value?(fields)

  defp static_pin_value?({:call, name, args}) when Literal.is_constructor(name),
    do: Enum.all?(args, &static_pin_value?/1)

  defp static_pin_value?(_), do: false

  defp if_condition(tokens, file, line) do
    expression(tokens, file, line, 1)
  rescue
    Parser.Error -> nil
  end

  defp if_keyword_options([{"[", position} | tokens], file, _line) do
    {options, rest} = arguments(tokens, "]", file, position)
    {if_list_arguments(options), rest}
  end

  defp if_keyword_options(tokens, file, line) do
    {options, rest} = if_options(tokens, file, line, [])

    if options != [] and !Enum.any?(options, &match?({:option, "do", _}, &1)),
      do: Parser.error!(file, line, "expected a 'do:' branch for if")

    {options, rest}
  end

  defp if_options(tokens, file, line, options) do
    case Parser.block_keyword(tokens, file, ["do", "else"]) do
      {key, token, rest} ->
        if Enum.any?(options, &match?({:option, ^key, _}, &1)),
          do: Parser.error!(file, token, "duplicate '#{key}:' branch for if")

        {value, rest} = expression_with_boundary(rest, file, line, 1)
        options = [{:option, key, value} | options]

        case skip_lines(rest) do
          [{",", _} | tail] ->
            tail = skip_lines(tail)

            if Parser.block_keyword(tail, file, ["do", "else"]),
              do: if_options(tail, file, line, options),
              else: {Enum.reverse(options), rest}

          _ ->
            {Enum.reverse(options), rest}
        end

      nil ->
        {options, tokens}
    end
  end

  defp if_block([condition], tokens, file, line) do
    {body, rest} = expression(tokens, file, line, 1)
    args = [condition, {:option, "do", body}]

    case rest do
      [{"end", _} | rest] ->
        {{:call, "if", args}, rest}

      [{"else", _} | tokens] ->
        {body, rest} = expression(tokens, file, line, 1)

        case rest do
          [{"end", _} | rest] -> {{:call, "if", args ++ [{:option, "else", body}]}, rest}
          _ -> Parser.error!(file, line, "expected 'end' to close if")
        end

      _ ->
        Parser.error!(file, line, "expected 'else' or 'end' after the if branch")
    end
  end

  defp if_block(_args, _tokens, file, line),
    do: Parser.error!(file, line, "expected one condition before the if block")

  defp cond_keyword_body([{"[", {line, open}} | _], _file, {line, column})
       when open == column + 4,
       do: nil

  defp cond_keyword_body(tokens, file, line) do
    {tokens, closers} =
      case tokens do
        [{"(", _} | rest] -> {skip_lines(rest), [")"]}
        _ -> {tokens, []}
      end

    {tokens, closers} =
      case tokens do
        [{"[", _} | rest] -> {skip_lines(rest), ["]" | closers]}
        _ -> {tokens, closers}
      end

    with {"do", _, body} <- Parser.block_keyword(tokens, file, ["do"]),
         [{"(", opening} | clauses] <- skip_lines(body) do
      {cond, rest} = cond_block(skip_lines(clauses), ")", file, opening, [])
      {cond, Enum.reduce(closers, rest, &close_cond_keywords(&2, &1, file, line))}
    else
      _ -> nil
    end
  end

  defp close_cond_keywords(tokens, closer, file, position) do
    tokens =
      case skip_lines(tokens) do
        [{",", _} | rest] -> skip_lines(rest)
        tokens -> tokens
      end

    case tokens do
      [{^closer, _} | rest] -> rest
      [token | _] -> Parser.error!(file, token, "expected '#{closer}' after the cond body")
      [] -> Parser.error!(file, position, "expected '#{closer}' after the cond body")
    end
  end

  defp cond_block([{closer, _} | _], closer, file, line, []),
    do: Parser.error!(file, line, "expected at least one cond branch")

  defp cond_block([{closer, _} | rest], closer, _file, _line, branches),
    do: {{:call, "cond", Enum.reverse(branches)}, rest}

  defp cond_block([], closer, file, line, _branches),
    do: Parser.error!(file, line, "expected '#{closer}' to close cond")

  defp cond_block([{token, _} | _], closer, file, line, _branches)
       when token in ["end", ")", "]", "}"],
       do: Parser.error!(file, line, "expected '#{closer}' to close cond")

  defp cond_block([{";", _} | rest], closer, file, line, branches),
    do: cond_block(skip_lines(rest), closer, file, line, branches)

  defp cond_block([{_, branch_line} | _] = tokens, closer, file, line, branches) do
    {condition, rest} = expression(tokens, file, branch_line, 1)

    case rest do
      [{arrow, _} | rest] when arrow in ["->", "=>"] ->
        {result, rest} = expression(rest, file, branch_line, 1)
        cond_block(rest, closer, file, line, [{:entry, condition, result} | branches])

      _ ->
        Parser.error!(file, branch_line, "expected '->' after the cond condition")
    end
  end

  defp parenthesized([{")", _} | rest], _file, _line), do: {{:tuple, []}, rest}

  defp parenthesized(rest, file, line) do
    {expression, rest} = expression(rest, file, line, 1)

    case {expression, rest} do
      {{:unary, :not, operand}, [{")", _} | rest]} ->
        {{:grouped_not, operand}, rest}

      {_, [{")", _} | rest]} ->
        {expression, rest}

      {_, [{",", _} | rest]} ->
        {values, rest} = argument_list(skip_lines(rest), ")", file, line, [expression])
        {Parser.tuple_value!(values, file, line), rest}

      _ ->
        Parser.error!(file, line, "unclosed expression group")
    end
  end

  defp skip_lines([{:end_line, _} | rest]), do: skip_lines(rest)
  defp skip_lines(tokens), do: tokens
end
