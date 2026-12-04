# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.Ash.Spark.Diagnostics do
  use Mix.Task

  @shortdoc "Checks Spark files and writes compiler diagnostics as JSON"

  @moduledoc """
  Checks the project's Spark sources in the current compiler process.

      mix ash.spark.diagnostics --output diagnostics.json

  Additional Spark paths can be supplied for files outside the configured
  source globs. Use `--input` with a JSON object mapping Spark paths to
  unsaved source text. Run in a separate Mix process to isolate the compiled
  modules.
  """

  @impl Mix.Task
  def run(args) do
    {opts, extra_paths} = OptionParser.parse!(args, strict: [output: :string, input: :string])
    output = Keyword.fetch!(opts, :output)
    Mix.Task.run("loadpaths")
    Mix.Task.run("loadconfig")

    buffers =
      case opts[:input] do
        nil ->
          %{}

        input ->
          input
          |> File.read!()
          |> Jason.decode!()
          |> Map.new(fn {file, contents} -> {Path.expand(file), contents} end)
      end

    sources =
      (Mix.Tasks.Compile.AshSpark.sources() ++ extra_paths ++ Map.keys(buffers))
      |> Enum.map(&Path.expand/1)
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.filter(fn file ->
        Path.extname(file) == ".spark" && (Map.has_key?(buffers, file) || File.regular?(file))
      end)
      |> Enum.map(fn file -> {file, Map.get_lazy(buffers, file, fn -> File.read!(file) end)} end)

    diagnostics =
      Ash.SparkFile.Diagnostics.check(sources, Mix.Tasks.Ash.Spark.Generate.compiler_options())

    File.write!(output, Jason.encode!(diagnostics))
  end
end
