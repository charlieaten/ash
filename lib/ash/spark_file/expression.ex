# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Expression do
  @moduledoc false

  import Ash.SparkFile, only: [call: 2, error!: 2, name!: 2]
  alias Ash.SparkFile.Parser

  @operators %{
    "or" => {1, :or},
    "||" => {1, :||},
    "and" => {2, :and},
    "&&" => {2, :&&},
    "==" => {3, :==},
    "!=" => {3, :!=},
    ">" => {3, :>},
    "<" => {3, :<},
    ">=" => {3, :>=},
    "<=" => {3, :<=},
    "in" => {3, :in},
    "<>" => {4, :<>},
    "+" => {4, :+},
    "-" => {4, :-},
    "*" => {5, :*},
    "/" => {5, :/}
  }
  @name ~r/\A[A-Za-z_][A-Za-z_0-9]*[?!]?\z/
  @path ~r/\A[A-Za-z_][A-Za-z_0-9]*(?:\.[A-Za-z_][A-Za-z_0-9]*)*\z/

  def parse_call!(name, tokens, file, line) do
    {arguments, rest} = arguments(tokens, ")", file, line)
    {{:call, name, arguments}, rest}
  end

  def emit({:unary, operator, operand}, node), do: call(operator, [emit(operand, node)])

  def emit({:operator, operator, left, right}, node) do
    call(operator, [emit(left, node), emit(right, node)])
  end

  def emit({:call, name, args}, node) do
    features = [:exists, :parent, :source, :parent_expr, :if, :cond, :ref, :type]
    builtins = Enum.map(Ash.Filter.builtin_functions(), & &1.name())

    case Enum.find(features ++ builtins, &(Atom.to_string(&1) == name)) do
      nil -> error!(node, "unsupported expression call '#{name}'")
      function -> call(function, emit_arguments(args, node))
    end
  end

  def emit({:list, values}, node), do: Enum.map(values, &emit(&1, node))
  def emit({:tuple, values}, node), do: {:{}, [], Enum.map(values, &emit(&1, node))}
  def emit({:map, entries}, node), do: {:%{}, [], Enum.map(entries, &emit(&1, node))}
  def emit({:option, key, value}, node), do: {String.to_atom(key), emit(value, node)}
  def emit({:literal, value}, _node), do: value
  def emit({:symbol, name}, node), do: name!(node, name)

  def emit({:reference, [scope | path]}, node) when scope in ["actor", "arg", "context"] do
    case {scope, path} do
      {"arg", [name]} ->
        call(:^, [call(:arg, [name!(node, name)])])

      {scope, [_ | _] = path} when scope in ["actor", "context"] ->
        parts = Enum.map(path, &name!(node, &1))
        argument = if length(parts) == 1, do: hd(parts), else: parts
        function = if scope == "actor", do: :actor, else: :context
        call(:^, [call(function, [argument])])

      _ ->
        error!(node, "expected a #{scope} reference in the form #{scope}.field")
    end
  end

  def emit({:reference, [<<initial, _::binary>> | _] = path}, node) when initial in ?A..?Z,
    do: Ash.SparkFile.module!(node, Enum.join(path, "."))

  def emit({:reference, [field | path]}, node) do
    Enum.reduce(path, {name!(node, field), [], nil}, fn field, parent ->
      {{:., [], [parent, name!(node, field)]}, [no_parens: true], []}
    end)
  end

  defp emit_arguments(arguments, node) do
    {positional, options} =
      Enum.split_while(arguments, fn value -> !match?({:option, _, _}, value) end)

    positional = Enum.map(positional, &emit(&1, node))

    if options == [] do
      positional
    else
      positional ++ [Enum.map(options, &emit(&1, node))]
    end
  end

  defp arguments(tokens, close, file, line) do
    case skip_lines(tokens) do
      [{^close, _} | rest] -> {[], rest}
      tokens -> argument_list(tokens, close, file, line, [])
    end
  end

  defp argument_list(tokens, close, file, line, arguments) do
    {argument, rest} = argument(tokens, file, line)
    arguments = [argument | arguments]

    case skip_lines(rest) do
      [{^close, _} | rest] -> {Enum.reverse(arguments), rest}
      [{",", _} | rest] -> argument_list(rest, close, file, line, arguments)
      [{_, location} | _] -> Parser.error!(file, location, "expected ',' or '#{close}'")
      [] -> Parser.error!(file, line, "expected '#{close}'")
    end
  end

  defp argument([{key, _}, {":", _} | rest], file, line) when is_binary(key) do
    if !Regex.match?(@name, key), do: Parser.error!(file, line, "expected an option name")
    {value, rest} = expression(rest, file, line, 1)
    {{:option, key, value}, rest}
  end

  defp argument(tokens, file, line), do: expression(tokens, file, line, 1)

  defp expression(tokens, file, line, minimum) do
    {left, rest} = term(skip_lines(tokens), file, line)
    operators(left, skip_lines(rest), file, line, minimum)
  end

  defp operators(left, [{operator, _} | rest] = tokens, file, line, minimum) do
    case @operators[operator] do
      {precedence, operator} when precedence >= minimum ->
        {right, rest} = expression(rest, file, line, precedence + 1)
        operators({:operator, operator, left, right}, rest, file, line, minimum)

      _ ->
        {left, tokens}
    end
  end

  defp operators(left, [], _file, _line, _minimum), do: {left, []}

  defp term([{"[", line} | rest], file, _) do
    {values, rest} = arguments(rest, "]", file, line)
    {{:list, values}, rest}
  end

  defp term([{"%", line}, {"{", _} | rest], file, _) do
    {values, rest} = arguments(rest, "}", file, line)

    if !Enum.all?(values, &match?({:option, _, _}, &1)),
      do: Parser.error!(file, line, "expected named entries in the map")

    {{:map, values}, rest}
  end

  defp term([{"(", line} | rest], file, _) do
    {expression, rest} = expression(rest, file, line, 1)

    case rest do
      [{")", _} | rest] -> {expression, rest}
      _ -> Parser.error!(file, line, "unclosed expression group")
    end
  end

  defp term([{":", line}, {name, _} | rest], file, _) do
    if is_binary(name) and Regex.match?(~r/\A[A-Za-z_][A-Za-z_0-9]*\z/, name) do
      {{:symbol, name}, rest}
    else
      Parser.error!(file, line, "expected a symbol after ':'")
    end
  end

  defp term([{"\"" <> _ = string, line} | rest], file, _) do
    case Jason.decode(string) do
      {:ok, value} -> {{:literal, value}, rest}
      {:error, _} -> Parser.error!(file, line, "invalid string")
    end
  end

  defp term([{operator, _} | rest], file, line) when operator in ["not", "-"] do
    {operand, rest} = term(skip_lines(rest), file, line)
    operator = if operator == "not", do: :not, else: :-
    {{:unary, operator, operand}, rest}
  end

  defp term([{value, _} | rest], _file, _) when value in ["true", "false", "nil"],
    do: {{:literal, String.to_existing_atom(value)}, rest}

  defp term([{name, line}, {"(", _} | rest], file, _) do
    if !Regex.match?(@path, name), do: Parser.error!(file, line, "expected a function name")
    parse_call!(name, rest, file, line)
  end

  defp term([{value, line} | rest], file, _) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} ->
        {{:literal, number}, rest}

      _ ->
        case Float.parse(value) do
          {number, ""} ->
            {{:literal, number}, rest}

          _ ->
            if Regex.match?(@path, value) do
              {{:reference, String.split(value, ".")}, rest}
            else
              Parser.error!(file, line, "expected an expression, got #{inspect(value)}")
            end
        end
    end
  end

  defp term(_, file, line), do: Parser.error!(file, line, "expected an expression")

  defp skip_lines([{:end_line, _} | rest]), do: skip_lines(rest)
  defp skip_lines(tokens), do: tokens
end
