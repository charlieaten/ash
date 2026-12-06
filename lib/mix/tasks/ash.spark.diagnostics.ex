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

    sources = Mix.Tasks.Compile.AshSpark.source_contents(extra_paths, opts[:input])

    compiler_options = Mix.Tasks.Ash.Spark.Generate.compiler_options()

    diagnostics =
      if catalog_path = System.get_env("ASH_SPARK_EXPRESSION_CATALOG") do
        {diagnostics, catalog} =
          Ash.SparkFile.Diagnostics.check_with_expression_catalog(sources, compiler_options)

        File.write!(catalog_path, Jason.encode!(catalog))
        diagnostics
      else
        Ash.SparkFile.Diagnostics.check(sources, compiler_options)
      end

    File.write!(output, Jason.encode!(diagnostics))
  end
end
