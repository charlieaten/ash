# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.SchemaCoverageTest do
  use ExUnit.Case, async: true

  # The runtime fixtures test behavior with real options and persisted records.
  # This check covers the syntax tree of every current schema entry, including
  # ones that require an external data layer or application-specific modules.
  @schemas [
    {"resource", Ash.Resource.Dsl},
    {"resource", Ash.Policy.Authorizer},
    {"resource", Ash.Notifier.PubSub},
    {"resource", Ash.DataLayer.Ets},
    {"resource", Ash.DataLayer.Mnesia},
    {"domain", Ash.Domain.Dsl},
    {"typed_struct", Ash.TypedStruct.Dsl},
    {"signals", Ash.Signals.Dsl},
    {"reactor", Reactor.Dsl},
    {"reactor", Ash.Reactor}
  ]

  for {scope, extension} <- @schemas do
    test "#{inspect(extension)} declarations lower at #{scope} scope" do
      extension = unquote(extension)

      declarations =
        Enum.flat_map(extension.sections(), fn section ->
          if section.top_level?, do: section_children(section), else: [section(section)]
        end)

      patches =
        for %Spark.Dsl.Patch.AddEntity{section_path: [:reactor], entity: entity} <-
              extension.dsl_patches() do
          entity(entity)
        end

      assert_converts(unquote(scope), declarations ++ patches)
    end
  end

  test "the editor grammar lists every core DSL section" do
    grammar = editor_grammar()

    section_patterns =
      for %{
            "captures" => %{"1" => %{"name" => "keyword.control.section.ash-spark"}},
            "match" => pattern
          } <-
            get_in(grammar, ["repository", "declarations", "patterns"]) do
        Regex.compile!(pattern)
      end

    for {_scope, extension} <- @schemas, section <- sections(extension.sections()) do
      assert Enum.any?(
               section_patterns,
               &(Regex.run(&1, "    #{section} {", capture: :all_but_first) == [
                   to_string(section)
                 ])
             ),
             "Missing editor section scope for #{inspect(extension)}.#{section}"
    end
  end

  test "all core type aliases lower as bare values and have an editor scope" do
    grammar = editor_grammar()

    type_patterns =
      for %{"name" => "storage.type.ash-spark", "match" => pattern} <-
            get_in(grammar, ["repository", "tokens", "patterns"]) do
        Regex.compile!(pattern)
      end

    aliases = Keyword.keys(Ash.Type.Registry.builtin_short_names())

    for type <- [:array | aliases] do
      assert Enum.any?(type_patterns, &(Regex.run(&1, to_string(type)) == [to_string(type)])),
             "Missing editor type scope for #{type}"
    end

    attributes = Enum.map_join(aliases, "\n", &"attribute #{&1}, #{&1}")
    source = "spark 1\nresource Surface {\ndomain Scope\nattributes {\n#{attributes}\n}\n}"

    [_use, {:attributes, _, _} = attributes] =
      [{"type_aliases.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.string_to_quoted!()
      |> module_body()

    assert shape(attributes) == {:attributes, [], Enum.map(aliases, &{:attribute, [&1, &1], nil})}
  end

  test "the editor grammar scopes named core DSL entities" do
    name_patterns =
      for %{
            "captures" => %{"3" => %{"name" => scope}},
            "match" => pattern
          } <- get_in(editor_grammar(), ["repository", "declarations", "patterns"]),
          scope in ["entity.name.function.ash-spark", "variable.other.property.ash-spark"] do
        Regex.compile!(pattern)
      end

    for {_scope, extension} <- @schemas,
        entity <- section_entities(extension.sections()) ++ patched_entities(extension),
        [first | rest] <- [entity.args],
        argument_name(first) == :name do
      arguments = Enum.join(["example_name" | Enum.map(rest, fn _ -> ":sample" end)], ", ")
      header = "    #{entity.name} #{arguments}"

      assert Enum.any?(name_patterns, fn pattern ->
               Regex.run(pattern, header, capture: [3]) == [
                 "example_name"
               ]
             end),
             "Missing editor name scope for #{inspect(extension)}.#{entity.name}"
    end
  end

  defp section_entities(sections) do
    Enum.flat_map(sections, fn section ->
      entity_tree(section.entities) ++ section_entities(section.sections)
    end)
  end

  defp patched_entities(extension) do
    for %Spark.Dsl.Patch.AddEntity{entity: entity} <- extension.dsl_patches(),
        nested <- entity_tree([entity]),
        do: nested
  end

  defp entity_tree(entities) do
    Enum.flat_map(entities, fn entity ->
      [entity | Enum.flat_map(entity.entities, fn {_key, children} -> entity_tree(children) end)]
    end)
  end

  defp editor_grammar do
    Path.expand("../../tools/spark-vscode/syntaxes/ash-spark.tmLanguage.json", __DIR__)
    |> File.read!()
    |> Jason.decode!()
  end

  defp sections(sections) do
    Enum.flat_map(sections, fn section -> [section.name | sections(section.sections)] end)
  end

  defp assert_converts(scope, declarations) do
    prefix = if scope == "resource", do: "domain Scope\n", else: ""
    source = "spark 1\n#{scope} Surface {\n#{prefix}#{render(declarations)}\n}"

    module_body =
      [{"schema.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.string_to_quoted!()
      |> module_body()

    [_use | body] = module_body

    assert Enum.map(body, &shape/1) == declarations
  end

  defp module_body({:__block__, _, definitions}) do
    definitions
    |> Enum.find(fn
      {:defmodule, _, [{:__aliases__, _, [:Surface]}, _]} -> true
      _ -> false
    end)
    |> module_body()
  end

  defp module_body({:defmodule, _, [_module, [do: {:__block__, _, body}]]}), do: body

  defp section(section), do: {section.name, [], section_children(section)}

  defp section_children(section) do
    options(section.schema) ++
      Enum.map(section.entities, &entity/1) ++ Enum.map(section.sections, &section/1)
  end

  defp entity(entity) do
    args = Enum.map(entity.args, fn _ -> :sample end)

    option_schema = Keyword.drop(entity.schema, Enum.map(entity.args, &argument_name/1))
    nested = Enum.flat_map(entity.entities, fn {_key, items} -> Enum.map(items, &entity/1) end)

    {entity.name, args, options(option_schema) ++ nested}
  end

  defp argument_name({:optional, name, _default}), do: name
  defp argument_name({:optional, name}), do: name
  defp argument_name(name), do: name
  defp options(schema), do: Enum.map(schema, fn {name, _} -> {name, [:sample], nil} end)

  defp render(declarations) do
    Enum.map_join(declarations, "\n", fn {name, args, children} ->
      header = Enum.join([name | Enum.map(args, &inspect/1)], " ")

      if is_nil(children), do: header, else: "#{header} {\n#{render(children)}\n}"
    end)
  end

  defp shape({name, _, args}) do
    case List.pop_at(args, -1) do
      {[do: {:__block__, _, body}], positional} -> {name, positional, Enum.map(body, &shape/1)}
      {[do: nil], positional} -> {name, positional, []}
      {[do: statement], positional} -> {name, positional, [shape(statement)]}
      _ -> {name, args, nil}
    end
  end
end
