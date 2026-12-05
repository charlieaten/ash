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

  for {scope, extension} <- @schemas,
      form <- [:block, :inline, :mixed],
      calls <- [:bare, :parenthesized],
      blocks <- [:do_end, :grouped_do, :keyword_do, :keyword_do_first, :keyword_then_block] do
    argument_forms = if blocks == :keyword_then_block, do: [:all], else: [:all, :required]

    test "#{inspect(extension)} lowers at #{scope} scope with #{form} options, #{calls} calls, and #{blocks} blocks" do
      extension = unquote(extension)
      form = unquote(form)
      calls = unquote(calls)
      blocks = unquote(blocks)

      for argument_form <- unquote(argument_forms) do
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

        assert_converts(unquote(scope), declarations ++ patches, {form, calls, blocks})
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

    for name <- [:array | Keyword.keys(Ash.Type.Registry.builtin_short_names())] do
      assert Regex.run(type, "attribute sample_field, #{name}") == [to_string(name)],
             "Missing Grok type scope for #{name}"
    end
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

  if System.get_env("SPARK_EDITOR_MODULES") do
    @tag :tmp_dir
    test "the installed TextMate engine highlights core DSL samples", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "schema_probes.json")
      File.write!(path, Jason.encode!(editor_probes()))
      script = Path.expand("../../tools/spark-vscode/check_highlighting.cjs", __DIR__)

      {output, status} = System.cmd("node", [script, "--schema", path], stderr_to_stdout: true)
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

  defp expected({:bare, declaration}), do: expected(declaration)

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

  defp bare_entity?(%{name: :argument, target: target}),
    do:
      target in [
        Ash.Resource.Actions.Argument,
        Ash.Resource.Calculation.Argument,
        Ash.Signals.Field
      ]

  defp bare_entity?(%{name: name, target: target})
       when name in [:create, :read, :update, :destroy, :action],
       do:
         target in [
           Ash.Resource.Actions.Action,
           Ash.Resource.Actions.Create,
           Ash.Resource.Actions.Destroy,
           Ash.Resource.Actions.Read,
           Ash.Resource.Actions.Update
         ]

  defp bare_entity?(%{name: :calculate, target: target}), do: target == Ash.Resource.Calculation
  defp bare_entity?(%{name: :identity, target: target}), do: target == Ash.Resource.Identity
  defp bare_entity?(%{target: Ash.Resource.Aggregate}), do: true
  defp bare_entity?(%{target: Ash.Resource.Aggregate.JoinFilter}), do: true

  defp bare_entity?(%{target: target})
       when target in [
              Ash.Domain.Dsl.ResourceReference,
              Ash.Notifier.PubSub.Publication,
              Ash.Policy.Check,
              Ash.Policy.FieldPolicy,
              Ash.Policy.Policy,
              Ash.Policy.PolicyGroup,
              Ash.Resource.Actions.Emit,
              Ash.Resource.Actions.Metadata,
              Ash.Resource.Attribute,
              Ash.Resource.Actions.PipeThrough,
              Ash.Resource.Actions.Read.Pagination,
              Ash.Resource.CalculationInterface,
              Ash.Resource.Change,
              Ash.Resource.Dsl.Filter,
              Ash.Resource.Interface,
              Ash.Resource.Interface.CustomInput,
              Ash.Resource.Interface.CustomInput.Transform,
              Ash.Resource.Pipeline,
              Ash.Resource.Preparation,
              Ash.Resource.SignalListener,
              Ash.Resource.SignalSource,
              Ash.Signals.Signal,
              Ash.TypedStruct.Field,
              Ash.Resource.Validation
            ],
       do: true

  defp bare_entity?(%{name: name}),
    do: name in [:attribute, :belongs_to, :has_one, :has_many, :many_to_many]

  defp entity(entity, form, argument_form) do
    args = Enum.map(arguments(entity, argument_form), &:"sample_#{argument_name(&1)}")
    option_schema = entity_option_schema(entity)

    nested =
      Enum.flat_map(entity.entities, fn {_key, items} ->
        Enum.map(items, &entity(&1, form, argument_form))
      end)

    bare? = bare_entity?(entity)

    form =
      if bare? and (form == :mixed or nested != []),
        do: :block,
        else: form

    {inline, block} =
      case form do
        :inline -> {option_schema, []}
        :block -> {[], option_schema}
        :mixed -> Enum.split(option_schema, div(length(option_schema) + 1, 2))
      end

    inline_options = Keyword.new(inline, fn {key, _} -> {key, :sample} end)
    children = options(block) ++ nested
    children = if bare? and children == [], do: nil, else: children
    declaration = {entity.name, append_options(args, inline_options), children}
    if bare?, do: {:bare, declaration}, else: declaration
  end

  defp entity_option_schema(entity),
    do: Keyword.drop(entity.schema, Enum.map(entity.args, &argument_name/1))

  defp argument_name({:optional, name, _default}), do: name
  defp argument_name({:optional, name}), do: name
  defp argument_name(name), do: name
  defp options(schema), do: Enum.map(schema, fn {name, _} -> {name, [:sample], nil} end)

  defp render(declarations, form), do: Enum.map_join(declarations, "\n", &render_node(&1, form))

  defp render_node({:section, name, options, members}, {options_form, _, _} = form) do
    {inline, block} =
      case options_form do
        :inline -> {options, []}
        :block -> {[], options}
        :mixed -> Enum.split(options, div(length(options) + 1, 2))
      end

    inline = Enum.map(inline, fn {key, [value], nil} -> {key, value} end)
    args = if inline == [], do: [], else: [inline]
    children = block ++ members
    children = if inline != [] and children == [], do: nil, else: children
    render_node({name, args, children}, form)
  end

  defp render_node({:bare, {name, args, children}}, {options_form, _, blocks}) do
    header = "#{name} " <> Enum.map_join(args, ", ", &render_argument/1)

    case children do
      nil -> header
      children -> "#{header} do\n#{render(children, {options_form, :bare, blocks})}\nend"
    end
  end

  defp render_node({name, original_args, children}, {_, call_form, blocks} = form) do
    args = Enum.map(original_args, &render_argument/1)

    {last, positional} = List.pop_at(args, -1)

    {options, positional} =
      if is_list(List.last(original_args)), do: {[last], positional}, else: {[], args}

    case {children, blocks} do
      {nil, format} when format in [:keyword_do, :keyword_do_first] and options != [] ->
        render_keyword_list(name, positional, options, call_form)

      {nil, _} ->
        render_header(name, args, call_form)

      {children, :keyword_then_block} when options != [] ->
        "#{render_keyword_list(name, positional, options, call_form)} do\n#{render(children, form)}\nend"

      {children, format} when format in [:do_end, :keyword_then_block] ->
        "#{render_header(name, args, call_form)} do\n#{render(children, form)}\nend"

      {children, format} when format in [:keyword_do, :keyword_do_first] ->
        block = "do: (\n#{render(children, form)}\n)"
        keywords = if format == :keyword_do_first, do: [block | options], else: options ++ [block]
        render_keyword_list(name, positional, keywords, call_form)

      {children, :grouped_do} ->
        body = "do: (\n#{render(children, form)}\n)"

        case call_form do
          :bare when args != [] -> render_header(name, args, :bare) <> ", " <> body
          _ -> render_header(name, args ++ [body], call_form)
        end
    end
  end

  defp render_keyword_list(name, positional, keywords, call_form) do
    arguments = positional ++ ["[" <> Enum.join(keywords, ", ") <> "]"]

    case call_form do
      :bare -> render_header(name, [Enum.join(arguments, ", ")], :bare)
      :parenthesized -> render_header(name, arguments, :parenthesized)
    end
  end

  defp render_header(name, args, :bare), do: Enum.join([name | args], " ")
  defp render_header(name, args, :parenthesized), do: "#{name}(#{Enum.join(args, ", ")})"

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
