# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Expression do
  @moduledoc false

  import Ash.SparkFile, only: [call: 2, error!: 2, name!: 2]
  alias Ash.SparkFile.Parser

  @operators %{"or" => {1, :or}, "and" => {2, :and}, "==" => {3, :==}, "!=" => {3, :!=}}
  @path ~r/\A[A-Za-z_][A-Za-z_0-9]*(?:\.[A-Za-z_][A-Za-z_0-9]*)*\z/

  def parse_call!(name, tokens, file, line) do
    {arguments, rest} = arguments(tokens, file, line)
    {{:call, name, arguments}, rest}
  end

  def emit({:operator, operator, left, right}, node) do
    call(operator, [emit(left, node), emit(right, node)])
  end

  def emit({:call, "exists", [{:reference, _} = path, condition]}, node) do
    call(:exists, [emit(path, node), emit(condition, node)])
  end

  def emit({:call, "is_nil", [value]}, node), do: call(:is_nil, [emit(value, node)])

  def emit({:call, name, _}, node), do: error!(node, "unsupported expression call '#{name}'")

  def emit({:literal, value}, _node), do: value
  def emit({:symbol, name}, node), do: name!(node, name)

  def emit({:reference, ["actor", field]}, node) do
    call(:^, [call(:actor, [name!(node, field)])])
  end

  def emit({:reference, ["actor" | _]}, node),
    do: error!(node, "expected an actor reference in the form actor.field")

  def emit({:reference, [field | path]}, node) do
    Enum.reduce(path, {name!(node, field), [], nil}, fn field, parent ->
      {{:., [], [parent, name!(node, field)]}, [no_parens: true], []}
    end)
  end

  defp arguments(tokens, file, line) do
    case skip_lines(tokens) do
      [{")", _} | rest] -> {[], rest}
      tokens -> argument_list(tokens, file, line, [])
    end
  end

  defp argument_list(tokens, file, line, arguments) do
    {argument, rest} = expression(tokens, file, line, 1)
    arguments = [argument | arguments]

    case skip_lines(rest) do
      [{")", _} | rest] -> {Enum.reverse(arguments), rest}
      [{",", _} | rest] -> argument_list(rest, file, line, arguments)
      [{_, location} | _] -> Parser.error!(file, location, "expected ',' or ')'")
      [] -> Parser.error!(file, line, "unclosed function call")
    end
  end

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

  defp term([{value, _} | rest], _file, _) when value in ["true", "false", "nil"],
    do: {{:literal, String.to_existing_atom(value)}, rest}

  defp term([{name, line}, {"(", _} | rest], file, _) do
    if !Regex.match?(@path, name), do: Parser.error!(file, line, "expected a function name")
    parse_call!(name, rest, file, line)
  end

  defp term([{value, line} | rest], file, _) do
    case Integer.parse(value) do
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

  defp term([], file, line), do: Parser.error!(file, line, "expected an expression")

  defp skip_lines([{:end_line, _} | rest]), do: skip_lines(rest)
  defp skip_lines(tokens), do: tokens
end
