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
  source globs. Run in a separate Mix process to isolate the compiled modules.
  """

  @impl Mix.Task
  def run(args) do
    {opts, extra_paths} = OptionParser.parse!(args, strict: [output: :string])
    output = Keyword.fetch!(opts, :output)
    Mix.Task.run("loadpaths")
    Mix.Task.run("loadconfig")

    sources =
      (Mix.Tasks.Compile.AshSpark.sources() ++ extra_paths)
      |> Enum.map(&Path.expand/1)
      |> Enum.uniq()
      |> Enum.filter(&(Path.extname(&1) == ".spark" and File.regular?(&1)))
      |> Enum.map(&{&1, File.read!(&1)})

    diagnostics =
      Ash.SparkFile.Diagnostics.check(sources, Mix.Tasks.Ash.Spark.Generate.compiler_options())

    File.write!(output, Jason.encode!(diagnostics))
  end
end
