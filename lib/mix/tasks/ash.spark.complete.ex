# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Mix.Tasks.Ash.Spark.Complete do
  use Mix.Task

  alias Ash.SparkFile.{Completion.Compiled, Hover}

  @shortdoc "Writes Spark DSL completion suggestions as JSON"

  @impl Mix.Task
  def run(args) do
    {opts, []} =
      OptionParser.parse!(args,
        strict: [input: :string, output: :string, buffers: :string, hover: :string]
      )

    Mix.Task.run("loadpaths")
    Mix.Task.run("loadconfig")

    prefix = opts |> Keyword.fetch!(:input) |> File.read!()
    config = Mix.Tasks.Ash.Spark.Generate.compiler_options()

    buffers = Mix.Tasks.Compile.AshSpark.read_buffers(opts[:buffers])

    document = completion_document(buffers, prefix, System.get_env("ASH_SPARK_COMPLETION_CURSOR"))

    project_sources = fn ->
      [] |> Mix.Tasks.Compile.AshSpark.source_contents(opts[:buffers]) |> Enum.map(&elem(&1, 1))
    end

    suggestions =
      case opts[:hover] && Hover.item(document, opts[:hover], project_sources, config) do
        nil ->
          case function_hover(opts, prefix, config, project_sources, document) do
            [] -> completion_items(prefix, config, project_sources, document)
            items -> items
          end

        item ->
          [item]
      end

    File.write!(Keyword.fetch!(opts, :output), Jason.encode!(suggestions))
  end

  defp function_hover(opts, prefix, config, project_sources, document) do
    if opts[:hover] && System.get_env("ASH_SPARK_FUNCTION_HOVER") == "1" do
      # Parse from inside the hovered call so an enclosing typed argument doesn't
      # turn the hover request into a request for fields.
      name = opts[:hover]

      completion_items(prefix <> name <> "(", config, project_sources, document, name)
      |> Enum.filter(&(&1.label == name and &1.kind == 3))
    else
      []
    end
  end

  defp completion_items(prefix, config, project_sources, document, function_hover \\ nil) do
    Ash.SparkFile.Completion.items(
      prefix,
      config[:extensions],
      config[:bindings],
      project_sources,
      document,
      &compiled_names/0,
      config[:behaviors],
      function_hover
    )
  end

  defp completion_document(buffers, prefix, cursor) do
    with cursor when is_binary(cursor) <- cursor,
         {:ok, %{"file" => file, "end" => cursor_end} = location} when is_binary(file) <-
           Jason.decode(cursor),
         contents when is_binary(contents) <- Map.get(buffers, Path.expand(file)) do
      {contents, cursor_end, location["position"]}
    else
      _ ->
        case Enum.filter(Map.values(buffers), &String.starts_with?(&1, prefix)) do
          [contents] -> contents
          _ -> nil
        end
    end
  end

  defp compiled_names do
    apps =
      case Mix.Project.apps_paths() do
        nil -> List.wrap(Mix.Project.config()[:app])
        paths -> Map.keys(paths)
      end

    names = Compiled.project_names(apps)

    if catalog_path = System.get_env("ASH_SPARK_EXPRESSION_CATALOG") do
      Map.put(names, :expression_functions, catalog_path |> File.read!() |> Jason.decode!())
    else
      names
    end
  end
end
