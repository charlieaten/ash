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
    if Path.extname(output) != ".ex", do: Mix.raise("output must have an .ex extension")

    sources = Enum.map(paths, &{&1, File.read!(&1)})
    sections = Application.get_env(:ash, :spark_file_sections, %{})
    bindings = Application.get_env(:ash, :spark_file_bindings, %{})
    extensions = Application.get_env(:ash, :spark_file_extensions, [])

    generated =
      Ash.SparkFile.compile!(sources,
        sections: sections,
        bindings: bindings,
        extensions: extensions
      )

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
end
