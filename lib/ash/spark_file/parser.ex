# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Parser do
  @moduledoc false

  defmodule Node do
    @moduledoc false
    defstruct [:name, :arguments, :children, :file, :line]
  end

  @word ~r/\A[A-Za-z_][A-Za-z_0-9.]*[?!]?\z/
  @argument ~r/\A(?:[A-Za-z_][A-Za-z_0-9.]*[?!]?|-?[0-9]+(?:\.[0-9]+)?)\z/
  alias Ash.SparkFile.Expression

  @token ~r/"(?:[^"\\]|\\.)*"|#[^\r\n]*|[ \t]+|[A-Za-z_][A-Za-z_0-9.]*(?:[?!](?!=))?|[0-9]+(?:\.[0-9]+)?|=>|==|!=|>=|<=|<>|\|\||&&|./u

  def parse!(file, source) do
    tokens =
      source
      |> String.split(~r/\r\n|\n|\r/)
      |> Enum.with_index(1)
      |> Enum.flat_map(fn {text, line} ->
        tokens = for [value] <- Regex.scan(@token, text), not ignored?(value), do: {value, line}
        tokens ++ [{:end_line, line}]
      end)

    {nodes, []} = declarations(tokens, file, nil, [])
    nodes
  end

  def error!(file, line, description) do
    raise CompileError, file: file, line: line, description: description
  end

  defp ignored?(text), do: String.starts_with?(text, ["#", " ", "\t"])

  defp declarations([{separator, _} | rest], file, block_line, nodes)
       when separator in [:end_line, ";"] do
    declarations(rest, file, block_line, nodes)
  end

  defp declarations([], _file, nil, nodes), do: {Enum.reverse(nodes), []}

  defp declarations([], file, block_line, _nodes) do
    error!(file, block_line, "unclosed block")
  end

  defp declarations([{"}", _} | rest], _file, block_line, nodes) when not is_nil(block_line),
    do: {Enum.reverse(nodes), rest}

  defp declarations([{name, line} | rest], file, block_line, nodes) do
    if !Regex.match?(@word, name),
      do: error!(file, line, "expected a declaration, got #{inspect(name)}")

    {arguments, rest} = arguments(rest, file, [])
    {children, rest} = block(rest, file)
    node = %Node{name: name, arguments: arguments, children: children, file: file, line: line}
    declarations(rest, file, block_line, [node | nodes])
  end

  defp block([{"{", line} | rest], file), do: declarations(rest, file, line, [])
  defp block(rest, _file), do: {nil, rest}

  defp arguments([{",", _} | rest], file, [_ | _] = arguments),
    do: arguments(rest, file, arguments)

  defp arguments([{value, _} | _] = rest, _file, arguments)
       when value in [:end_line, ";", "{", "}"],
       do: {Enum.reverse(arguments), rest}

  defp arguments([], _file, arguments), do: {Enum.reverse(arguments), []}

  defp arguments(tokens, file, arguments) do
    {value, rest} = value(tokens, file)
    arguments(rest, file, [value | arguments])
  end

  defp value([{name, line}, {"(", _} | rest], file) when is_binary(name) do
    if !Regex.match?(@word, name), do: error!(file, line, "expected a function name")
    Expression.parse_call!(name, rest, file, line)
  end

  defp value([{"[", line} | rest], file), do: values(rest, "]", file, line)

  defp value([{"(", line} | rest], file) do
    {values, rest} = values(rest, ")", file, line)
    {{:tuple, values}, rest}
  end

  defp value([{"%", line}, {"{", _} | rest], file) do
    {values, rest} = values(rest, "}", file, line)
    {{:map, values}, rest}
  end

  defp value([{"-", line}, {number, _} | rest], file) do
    if !(is_binary(number) and Regex.match?(~r/\A[0-9]+(?:\.[0-9]+)?\z/, number)),
      do: error!(file, line, "expected a number after '-'")

    {"-" <> number, rest}
  end

  defp value([{":", _}, {"*", _} | rest], _file), do: {{:symbol, "*"}, rest}

  defp value([{":", line}, {name, _} | rest], file) do
    if !(is_binary(name) and Regex.match?(@word, name)),
      do: error!(file, line, "expected a symbol after ':'")

    {{:symbol, name}, rest}
  end

  defp value([{key, line}, {delimiter, _} | rest], file)
       when is_binary(key) and delimiter in [":", "=>"] do
    {key, []} = value([{key, line}], file)
    {value, rest} = value(skip_lines(rest), file)
    entry = if delimiter == "=>", do: :map_entry, else: :option
    {{entry, key, value}, rest}
  end

  defp value([{"\"" <> _ = string, line} | rest], file) do
    case Jason.decode(string) do
      {:ok, value} -> {{:string, value}, rest}
      {:error, _} -> error!(file, line, "invalid string")
    end
  end

  defp value([{value, line} | rest], file) do
    if !(is_binary(value) and Regex.match?(@argument, value)),
      do: error!(file, line, "unexpected token #{inspect(value)}")

    {value, rest}
  end

  defp values(tokens, close, file, line) do
    case skip_lines(tokens) do
      [{^close, _} | rest] -> {[], rest}
      tokens -> value_list(tokens, close, file, line, [])
    end
  end

  defp value_list([], close, file, line, _values), do: error!(file, line, "expected '#{close}'")

  defp value_list(tokens, close, file, line, values) do
    {value, rest} = value(tokens, file)
    values = [value | values]

    case skip_lines(rest) do
      [{^close, _} | rest] -> {Enum.reverse(values), rest}
      [{",", _} | rest] -> value_list(skip_lines(rest), close, file, line, values)
      _ -> error!(file, line, "expected ',' or '#{close}'")
    end
  end

  defp skip_lines([{:end_line, _} | rest]), do: skip_lines(rest)
  defp skip_lines(tokens), do: tokens
end
