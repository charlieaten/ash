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
    {"domain", Ash.Policy.Authorizer},
    {"typed_struct", Ash.TypedStruct.Dsl},
    {"signals", Ash.Signals.Dsl},
    {"reactor", Reactor.Dsl},
    {"reactor", Ash.Reactor}
  ]

  test "the audit includes every Ash extension that contributes DSL declarations" do
    assert {:ok, modules} = :application.get_key(:ash, :modules)

    declared =
      for module <- modules,
          {:ok, {_, [attributes: attributes]}} <- [
            :beam_lib.chunks(:code.which(module), [:attributes])
          ],
          Spark.Dsl.Extension in List.flatten(Keyword.get_values(attributes, :behaviour)),
          module.sections() != [] or module.dsl_patches() != [],
          into: MapSet.new(),
          do: module

    audited = @schemas |> Enum.map(&elem(&1, 1)) |> MapSet.new() |> MapSet.delete(Reactor.Dsl)
    assert declared == audited
  end

  test "the editor offers every built-in expression function with its native signature" do
    source = """
    spark 1
    resource SchemaExpressionProbe do
      storage embedded
      relationships do
        belongs_to :owner, SchemaExpressionProbe
      end
      calculations do
        calculate :result, :term, expr(
    """

    items =
      source
      |> Ash.SparkFile.Completion.items()
      |> Map.new(&{&1.label, &1})

    for module <- Ash.Filter.builtin_functions() do
      name = Atom.to_string(module.name())
      assert %{kind: 3, detail: signature} = Map.fetch!(items, name)
      assert String.starts_with?(signature, name <> "(")
    end

    for {name, {signature, documentation}} <- Ash.SparkFile.Literal.portable_literals() do
      assert %{kind: 3, detail: ^signature, documentation: ^documentation} =
               Map.fetch!(items, name)
    end

    refute Map.has_key?(items, "Decimal.new")

    qualified = Ash.SparkFile.Completion.items(source <> "owner.")
    assert Enum.any?(qualified, &(&1.label == "string_length"))
    refute Enum.any?(qualified, &(&1.label == "decimal"))
  end

  for {scope, extension} <- @schemas,
      form <- [:block, :inline] do
    test "#{inspect(extension)} lowers at #{scope} scope with #{form} options" do
      extension = unquote(extension)
      form = unquote(form)

      for argument_form <- [:all, :required] do
        declarations =
          Enum.flat_map(extension.sections(), fn section ->
            if section.top_level?,
              do: section_children(section, form, argument_form),
              else: [section(section, form, argument_form)]
          end)

        patches =
          for %Spark.Dsl.Patch.AddEntity{section_path: [:reactor], entity: entity} <-
                extension.dsl_patches() do
            entity(entity, form, argument_form)
          end

        assert_converts(unquote(scope), declarations ++ patches, form)
      end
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
               &(Regex.run(&1, "    #{section} do", capture: :all_but_first) == [
                   to_string(section)
                 ])
             ),
             "Missing editor section scope for #{inspect(extension)}.#{section}"
    end
  end

  test "all core type aliases lower as explicit atom values and have an editor scope" do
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

    attributes = Enum.map_join(aliases, "\n", &"attribute :#{&1}, :#{&1}")
    source = "spark 1\nresource Surface do\ndomain Scope\nattributes do\n#{attributes}\nend\nend"

    [_use, {:attributes, _, _} = attributes] =
      [{"type_aliases.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.string_to_quoted!()
      |> module_body()

    assert shape(attributes) == {:attributes, [], Enum.map(aliases, &{:attribute, [&1, &1], nil})}
  end

  test "the Grok grammar scopes every core DSL section and built-in type" do
    path = Path.expand("../../.grok/syntaxes/ash-spark.sublime-syntax", __DIR__)

    %{"variables" => variables, "contexts" => %{"tokens" => rules}} =
      YamlElixir.read_from_file!(path)

    section =
      Enum.find(rules, &(get_in(&1, ["captures", 1]) == "entity.name.section.ash-spark"))

    type = Enum.find(rules, &(&1["scope"] == "support.type.ash-spark"))

    [section, type] =
      Enum.map([section, type], fn %{"match" => pattern} ->
        ~r/\{\{(\w+)\}\}/
        |> Regex.replace(pattern, fn _, name -> Map.fetch!(variables, name) end)
        |> Regex.compile!("u")
      end)

    for {_scope, extension} <- @schemas,
        name <- sections(extension.sections()),
        header <- ["    #{name} do", "    #{name}(", "resource do: #{name} do"] do
      assert List.last(Regex.scan(section, header, capture: [1])) == [to_string(name)],
             "Missing Grok section scope for #{inspect(extension)}.#{name} in #{inspect(header)}"
    end

    for name <- ~w(state_machine transitions) do
      assert Regex.run(section, "    #{name} do", capture: [1]) == [name]
    end

    for name <- [:array | Keyword.keys(Ash.Type.Registry.builtin_short_names())] do
      assert Regex.run(type, "attribute sample_field, #{name}") == [to_string(name)],
             "Missing Grok type scope for #{name}"
    end
  end

  test "the Grok grammar distinguishes fragment host kinds" do
    path = Path.expand("../../.grok/syntaxes/ash-spark.sublime-syntax", __DIR__)
    %{"contexts" => %{"main" => rules}} = YamlElixir.read_from_file!(path)
    rule = Enum.find(rules, &(get_in(&1, ["captures", 4]) == "storage.type.fragment.ash-spark"))
    pattern = Regex.compile!(rule["match"])

    for host <- ~w(resource domain signals typed_struct reactor) do
      assert Regex.run(pattern, "fragment Example.Fields for #{host} do", capture: [4]) == [host]
    end
  end

  test "the Grok grammar identifies helper calls and separates block delimiters from option keys" do
    path = Path.expand("../../.grok/syntaxes/ash-spark.sublime-syntax", __DIR__)

    %{"variables" => variables, "contexts" => %{"tokens" => rules}} =
      YamlElixir.read_from_file!(path)

    pattern = fn scope, marker ->
      %{"match" => match} =
        Enum.find(rules, &(&1["scope"] == scope && String.contains?(&1["match"], marker)))

      ~r/\{\{(\w+)\}\}/
      |> Regex.replace(match, fn _, name -> Map.fetch!(variables, name) end)
      |> Regex.compile!("u")
    end

    helper = pattern.("support.function.ash-spark", "{{helper_name}}")
    assert Regex.run(helper, "  authorize_if actor_is_admin()") == ["actor_is_admin"]
    assert Regex.run(helper, "  validate Checks.present(:title)") == ["Checks.present"]
    refute Regex.match?(helper, "  validate present :title")

    open = pattern.("keyword.control.ash-spark", "\\bdo")
    close = pattern.("keyword.control.ash-spark", "\\bend")
    assert Regex.run(open, "  policy always() do") == ["do"]
    assert Regex.run(close, "  end") == ["end"]
    refute Regex.match?(open, "  expr(if(active?, do: true))")
    refute Regex.match?(close, "  expr(%{end: true})")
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

  test "the editor grammar highlights inline entity options" do
    option_patterns =
      for %{"match" => pattern, "name" => "variable.parameter.option.ash-spark"} <-
            get_in(editor_grammar(), ["repository", "tokens", "patterns"]) do
        Regex.compile!(pattern)
      end

    keys =
      for {_scope, extension} <- @schemas,
          entity <- section_entities(extension.sections()) ++ patched_entities(extension),
          {key, _} <- entity_option_schema(entity),
          uniq: true,
          do: Atom.to_string(key)

    for key <- keys, separator <- [":", " : "] do
      assert Enum.any?(option_patterns, &(Regex.run(&1, "#{key}#{separator}:sample") == [key])),
             "Missing editor option scope for #{key}"
    end
  end

  if System.get_env("SPARK_EDITOR_MODULES") || System.get_env("SPARK_EDITOR_EXECUTABLE") do
    # VS Code and Cursor checks may run in separate Mix processes from the same checkout.
    @tag tmp_dir: System.pid()
    test "the installed TextMate engine highlights core DSL samples", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "schema_probes.json")
      File.write!(path, Jason.encode!(editor_probes()))
      script = Path.expand("../../tools/spark-vscode/check_highlighting.cjs", __DIR__)

      {runtime, env} =
        case System.get_env("SPARK_EDITOR_EXECUTABLE") do
          nil -> {"node", []}
          executable -> {executable, [{"ELECTRON_RUN_AS_NODE", "1"}]}
        end

      {output, status} =
        System.cmd(runtime, [script, "--schema", path], env: env, stderr_to_stdout: true)

      assert status == 0, output
    end

    defp editor_probes do
      sections_and_entities =
        Enum.flat_map(@schemas, fn {scope, extension} ->
          section_probes(extension.sections(), scope, extension, []) ++
            Enum.flat_map(extension.dsl_patches(), fn
              %Spark.Dsl.Patch.AddEntity{section_path: [:reactor], entity: entity} ->
                entity_probes([entity], scope, extension, [])

              _ ->
                []
            end)
        end)

      aliases =
        for name <- [:array | Keyword.keys(Ash.Type.Registry.builtin_short_names())] do
          type = if name == :array, do: "(array, string)", else: name

          probe(
            "type #{name}",
            "resource",
            ["attributes"],
            "attribute sample_field, #{type}",
            name,
            [
              "storage.type"
            ]
          )
        end

      Enum.uniq(sections_and_entities ++ aliases)
    end

    defp section_probes(sections, scope, extension, ancestors) do
      Enum.flat_map(sections, fn section ->
        {headers, ancestors} =
          if section.top_level? do
            {[], ancestors}
          else
            name = section.name

            header =
              probe(
                "#{inspect(extension)} section #{name}",
                scope,
                ancestors,
                "#{name} do end",
                name,
                [
                  "keyword.control.section"
                ]
              )

            {[header], [to_string(name) | ancestors]}
          end

        headers ++
          block_option_probes(
            section.schema,
            "#{inspect(extension)} #{section.name}",
            scope,
            ancestors
          ) ++
          entity_probes(section.entities, scope, extension, ancestors) ++
          section_probes(section.sections, scope, extension, ancestors)
      end)
    end

    defp entity_probes(entities, scope, extension, ancestors) do
      Enum.flat_map(entities, fn entity ->
        entity
        |> argument_forms()
        |> Enum.flat_map(&entity_form_probes(entity, &1, scope, extension, ancestors))
      end)
    end

    defp entity_form_probes(entity, arguments, scope, extension, ancestors) do
      args = Enum.map(arguments, fn _ -> ":sample" end)
      label = "#{inspect(extension)} #{entity.name}"
      head = Enum.join([entity.name, Enum.join(args, ", ")], " ") |> String.trim_trailing()

      names =
        case Enum.map(arguments, &argument_name/1) do
          [:name | _] ->
            for {header, token} <- [
                  {"#{entity.name} " <> Enum.join(["example_name" | Enum.drop(args, 1)], ", "),
                   "example_name"},
                  {"#{entity.name}(" <>
                     Enum.join([":example_name" | Enum.drop(args, 1)], ", ") <> ")",
                   ":example_name"}
                ] do
              probe("#{label} name", scope, ancestors, header, token, [
                "entity.name.function",
                "variable.other.property"
              ])
            end

          _ ->
            []
        end

      options =
        for {key, _} <- entity_option_schema(entity), separator <- [":", " : "] do
          options = Enum.join(args ++ ["#{key}#{separator}:sample"], ", ")

          probe("#{label} option #{key}", scope, ancestors, "#{entity.name} #{options}", key, [
            "variable.parameter.option"
          ])
        end

      names ++
        options ++
        block_option_probes(entity_option_schema(entity), label, scope, [head | ancestors]) ++
        Enum.flat_map(entity.entities, fn {_key, children} ->
          entity_probes(children, scope, extension, [head | ancestors])
        end)
    end

    defp argument_forms(entity),
      do: Enum.uniq(Enum.map([:all, :required], &arguments(entity, &1)))

    defp block_option_probes(schema, label, scope, ancestors) do
      for {key, schema} <- schema do
        sample =
          case schema[:type] do
            :string -> ~s("sample")
            {:in, [value | _]} -> inspect(value)
            _ -> ":sample"
          end

        probe("#{label} block option #{key}", scope, ancestors, "#{key} #{sample}", key, [
          "variable.parameter.option"
        ])
      end
    end

    defp probe(label, scope, ancestors, declaration, token, scopes) do
      declaration =
        Enum.reduce(ancestors, declaration, fn header, child ->
          "#{header} do\n  #{child}\nend"
        end)

      %{
        label: label,
        source: "#{scope} Surface do\n  #{declaration}\nend",
        line: length(ancestors) + 1,
        text: to_string(token),
        scopes: Enum.map(scopes, &(&1 <> ".ash-spark"))
      }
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

  defp assert_converts(scope, declarations, form) do
    prefix = if scope == "resource", do: "domain Scope\n", else: ""
    source = "spark 1\n#{scope} Surface do\n#{prefix}#{render(declarations, form)}\nend"

    sources = [{"schema.spark", source}]
    generated = Ash.SparkFile.compile!(sources)
    assert {^generated, _locations} = Ash.SparkFile.compile_with_locations!(sources)

    [_use | body] = generated |> Code.string_to_quoted!() |> module_body()

    assert Enum.map(body, &shape/1) == Enum.map(declarations, &expected/1)
  end

  defp expected({:section, name, options, children}),
    do: {name, [], options ++ Enum.map(children, &expected/1)}

  defp expected({name, args, children}) when is_list(children),
    do: {name, args, Enum.map(children, &expected/1)}

  defp expected(declaration), do: declaration

  defp module_body({:__block__, _, definitions}) do
    definitions
    |> Enum.find(fn
      {:defmodule, _, [{:__aliases__, _, [:Surface]}, _]} -> true
      _ -> false
    end)
    |> module_body()
  end

  defp module_body({:defmodule, _, [_module, [do: {:__block__, _, body}]]}), do: body

  defp section(section, form, argument_form),
    do:
      {:section, section.name, options(section.schema),
       section_members(section, form, argument_form)}

  defp section_children(section, form, argument_form),
    do: options(section.schema) ++ section_members(section, form, argument_form)

  defp section_members(section, form, argument_form),
    do:
      Enum.map(section.entities, &entity(&1, form, argument_form)) ++
        Enum.map(section.sections, &section(&1, form, argument_form))

  defp arguments(entity, :all), do: entity.args
  defp arguments(entity, :required), do: Enum.filter(entity.args, &is_atom/1)

  defp entity(entity, form, argument_form) do
    args = Enum.map(arguments(entity, argument_form), &:"sample_#{argument_name(&1)}")
    option_schema = entity_option_schema(entity)

    nested =
      Enum.flat_map(entity.entities, fn {_key, items} ->
        Enum.map(items, &entity(&1, form, argument_form))
      end)

    if form == :inline and nested == [] do
      inline = Keyword.new(option_schema, fn {key, _} -> {key, :sample} end)
      {entity.name, append_options(args, inline), nil}
    else
      children = options(option_schema) ++ nested
      {entity.name, args, if(children == [], do: nil, else: children)}
    end
  end

  defp entity_option_schema(entity),
    do: Keyword.drop(entity.schema, Enum.map(entity.args, &argument_name/1))

  defp argument_name({:optional, name, _default}), do: name
  defp argument_name({:optional, name}), do: name
  defp argument_name(name), do: name
  defp options(schema), do: Enum.map(schema, fn {name, _} -> {name, [:sample], nil} end)

  defp render(declarations, form), do: Enum.map_join(declarations, "\n", &render_node(&1, form))

  defp render_node({:section, name, options, members}, form),
    do: "#{name} do\n#{render(options ++ members, form)}\nend"

  defp render_node({name, args, children}, form) do
    arguments = Enum.map_join(args, ", ", &render_argument/1)
    header = String.trim_trailing("#{name} #{arguments}")

    case children do
      nil -> header
      children -> "#{header} do\n#{render(children, form)}\nend"
    end
  end

  defp render_argument(options) when is_list(options) do
    Enum.map_join(options, ", ", fn {key, value} -> "#{key}: #{inspect(value)}" end)
  end

  defp render_argument(value), do: inspect(value)

  defp shape({name, _, args}) do
    case List.pop_at(args, -1) do
      {options, positional} when is_list(options) ->
        case Keyword.pop(options, :do, :no_block) do
          {:no_block, _} -> {name, args, nil}
          {body, options} -> {name, append_options(positional, options), block_shape(body)}
        end

      _ ->
        {name, args, nil}
    end
  end

  defp append_options(positional, []), do: positional
  defp append_options(positional, options), do: positional ++ [options]

  defp block_shape({:__block__, _, body}), do: Enum.map(body, &shape/1)
  defp block_shape(nil), do: []
  defp block_shape(statement), do: [shape(statement)]
end
