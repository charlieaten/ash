# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.Ash.Spark.Generate do
  use Mix.Task

  @shortdoc "Generates Elixir Ash modules from .spark files"
  @moduledoc """
  Generates ordinary Ash resource and domain modules from Spark files.

      mix ash.spark.generate --output lib/my_app/generated/blog.ex spark/*.spark

  Pass all the source files that share domain declarations in one invocation.
  Run `mix compile` afterward to compile the generated modules with Ash.
  """

  @impl Mix.Task
  def run(args) do
    {options, paths} = OptionParser.parse!(args, strict: [output: :string])

    if !(match?([output: _], options) and paths != [] and
           Enum.all?(paths, &(Path.extname(&1) == ".spark"))) do
      Mix.raise("usage: mix ash.spark.generate --output FILE.ex SOURCE.spark [SOURCE.spark ...]")
    end

    generate!(Keyword.fetch!(options, :output), paths)
    :ok
  end

  @doc false
  def generate!(output, paths) do
    generated = Ash.SparkFile.compile!(sources!(output, paths), compiler_options())
    write_generated!(output, generated, paths)
  end

  @doc false
  def generate_for_compiler(output, paths) do
    sources = sources!(output, paths)

    case Ash.SparkFile.compile_with_diagnostics(sources, compiler_options()) do
      {:ok, generated} -> write_generated!(output, generated, paths)
      {:invalid, diagnostics} -> {:invalid, diagnostics, Map.new(sources)}
    end
  end

  defp sources!(output, paths) do
    if Path.extname(output) != ".ex", do: Mix.raise("output must have an .ex extension")
    Enum.map(paths, &{&1, File.read!(&1)})
  end

  defp write_generated!(output, generated, paths) do
    case File.read(output) do
      {:ok, ^generated} ->
        :noop

      {:ok, existing} ->
        if !Ash.SparkFile.generated?(existing),
          do: Mix.raise("refusing to overwrite non-generated file #{output}")

        File.write!(output, generated)

      {:error, :enoent} when paths == [] ->
        :noop

      {:error, :enoent} ->
        File.mkdir_p!(Path.dirname(output))
        File.write!(output, generated, [:exclusive])

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read", path: output
    end
  end

  @doc false
  def compiler_options do
    [
      sections: Application.get_env(:ash, :spark_file_sections, %{}),
      bindings: Application.get_env(:ash, :spark_file_bindings, %{}),
      behaviors: Application.get_env(:ash, :spark_file_behaviors, []),
      extensions: Application.get_env(:ash, :spark_file_extensions, [])
    ]
  end
end
