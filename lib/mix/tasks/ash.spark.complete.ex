# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.Ash.Spark.Complete do
  use Mix.Task

  @shortdoc "Writes Spark DSL completion suggestions as JSON"

  @impl Mix.Task
  def run(args) do
    {opts, []} =
      OptionParser.parse!(args, strict: [input: :string, output: :string, buffers: :string])

    Mix.Task.run("loadpaths")
    Mix.Task.run("loadconfig")

    prefix = opts |> Keyword.fetch!(:input) |> File.read!()
    config = Mix.Tasks.Ash.Spark.Generate.compiler_options()

    suggestions =
      Ash.SparkFile.Completion.items(prefix, config[:extensions], config[:bindings], fn ->
        [] |> Mix.Tasks.Compile.AshSpark.source_contents(opts[:buffers]) |> Enum.map(&elem(&1, 1))
      end)

    File.write!(Keyword.fetch!(opts, :output), Jason.encode!(suggestions))
  end
end
