# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Parser do
  @moduledoc false

  defmodule Node do
    @moduledoc false
    defstruct [:name, :arguments, :children, :file, :line]
  end

  @word ~r/\A[A-Za-z_][A-Za-z_0-9.]*\z/
  @argument ~r/\A(?:[A-Za-z_][A-Za-z_0-9.]*|[0-9]+)\z/
  alias Ash.SparkFile.Expression

  @token ~r/#[^\r\n]*|[ \t]+|[A-Za-z_][A-Za-z_0-9.]*|[0-9]+|==|!=|./u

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

  defp arguments([{name, line}, {"(", _} | rest], file, arguments) do
    if !Regex.match?(@word, name), do: error!(file, line, "expected a function name")
    {expression, rest} = Expression.parse_call!(name, rest, file, line)
    arguments(rest, file, [expression | arguments])
  end

  defp arguments([{"[", line} | rest], file, arguments) do
    {list, rest} = list(rest, file, line, [])
    arguments(rest, file, [list | arguments])
  end

  defp arguments([{",", _} | rest], file, [_ | _] = arguments),
    do: arguments(rest, file, arguments)

  defp arguments([{value, _} | _] = rest, _file, arguments)
       when value in [:end_line, ";", "{", "}"],
       do: {Enum.reverse(arguments), rest}

  defp arguments([], _file, arguments), do: {Enum.reverse(arguments), []}

  defp arguments([{value, line} | rest], file, arguments) do
    if !(is_binary(value) and Regex.match?(@argument, value)),
      do: error!(file, line, "unexpected token #{inspect(value)}")

    arguments(rest, file, [value | arguments])
  end

  defp list([{"]", _} | rest], _file, _line, []), do: {[], rest}

  defp list([{value, line} | rest], file, opening_line, values) do
    if !(is_binary(value) and Regex.match?(@word, value)),
      do: error!(file, line, "expected a name in the list")

    case rest do
      [{"]", _} | rest] -> {Enum.reverse([value | values]), rest}
      [{",", _} | rest] -> list(rest, file, opening_line, [value | values])
      _ -> error!(file, line, "expected ',' or ']'")
    end
  end

  defp list([], file, line, _values), do: error!(file, line, "unclosed list")
end
