# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.Compile.AshSpark do
  @moduledoc """
  Generates Ash modules from `.spark` files before Elixir compiles the project.

  Add the compiler before `:elixir` in `mix.exs`:

      compilers: [:ash_spark] ++ Mix.compilers()

  By default, it reads `spark/**/*.spark` and writes to
  `lib/generated/ash_spark.ex`. To use other paths, configure the project
  with a list of source globs and an output under an Elixir source directory:

      ash: [spark_files: [sources: ["resources/**/*.spark"], output: "lib/generated/resources.ex"]]

  The compiler processes the matching files together, so they can share
  domains and refer to each other. It writes new output only when the
  generated source changes. Removing a Spark file removes its declarations
  from the output, including when the last source file is removed.
  Syntax errors in multiple input files are reported together.

  Register extensions and bindings as for `mix ash.spark.generate`.
  Extension modules used to generate the Elixir source must already be available
  when the compiler runs, for example from a compiled dependency.
  """

  use Mix.Task.Compiler

  @recursive true

  @impl true
  def run(_args) do
    options = Mix.Project.config() |> Keyword.get(:ash, []) |> Keyword.get(:spark_files, [])
    output = Keyword.get(options, :output, "lib/generated/ash_spark.ex")

    case Mix.Tasks.Ash.Spark.Generate.generate_for_compiler(output, sources(options)) do
      {:invalid, diagnostics, sources} ->
        diagnostics = Enum.map(diagnostics, &mix_diagnostic(&1, sources))
        Enum.each(diagnostics, &Code.print_diagnostic/1)
        {:error, diagnostics}

      status ->
        status
    end
  end

  defp mix_diagnostic(diagnostic, sources) do
    file = Path.expand(diagnostic.file)
    {position, span} = source_range(diagnostic, Map.get(sources, diagnostic.file))

    %Mix.Task.Compiler.Diagnostic{
      file: file,
      source: file,
      position: position,
      span: span,
      severity: diagnostic.severity,
      message: diagnostic.message,
      compiler_name: "ash_spark"
    }
  end

  defp source_range(%{line: line, column: column, end_column: end_column}, source)
       when is_binary(source) and is_integer(column) and is_integer(end_column) do
    text = source |> String.split(~r/\r\n|\n|\r/) |> Enum.at(line - 1, "")
    graphemes = String.graphemes(text)

    {{line, source_column(graphemes, column)}, {line, source_column(graphemes, end_column)}}
  end

  defp source_range(%{line: line}, _source), do: {line, nil}

  # Editor diagnostics use UTF-16 offsets. Mix columns count graphemes from one.
  defp source_column(graphemes, offset) do
    {column, _} =
      Enum.reduce_while(graphemes, {1, offset}, fn grapheme, {column, remaining} ->
        width = grapheme |> :unicode.characters_to_binary(:utf8, {:utf16, :little}) |> byte_size()
        units = div(width, 2)

        if remaining < units,
          do: {:halt, {column, remaining}},
          else: {:cont, {column + 1, remaining - units}}
      end)

    column
  end

  @doc false
  def sources do
    Mix.Project.config()
    |> Keyword.get(:ash, [])
    |> Keyword.get(:spark_files, [])
    |> sources()
  end

  @doc false
  def source_contents(extra_paths, buffer_file) do
    buffers = read_buffers(buffer_file)

    (sources() ++ extra_paths ++ Map.keys(buffers))
    |> Enum.map(&Path.expand/1)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.filter(fn file ->
      Path.extname(file) == ".spark" && (Map.has_key?(buffers, file) || File.regular?(file))
    end)
    |> Enum.map(fn file -> {file, Map.get_lazy(buffers, file, fn -> File.read!(file) end)} end)
  end

  @doc false
  def read_buffers(nil), do: %{}

  def read_buffers(buffer_file) do
    buffer_file
    |> File.read!()
    |> Jason.decode!()
    |> Map.new(fn {file, contents} -> {Path.expand(file), contents} end)
  end

  defp sources(options) do
    options
    |> Keyword.get(:sources, ["spark/**/*.spark"])
    |> Enum.flat_map(&Path.wildcard/1)
    |> Enum.filter(&(Path.extname(&1) == ".spark" and File.regular?(&1)))
    |> Enum.uniq()
    |> Enum.sort()
  end
end
