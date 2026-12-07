# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFileTest do
  use ExUnit.Case, async: false

  alias Ash.SparkFile

  defmodule SearchExtension do
    @search %Spark.Dsl.Section{
      name: :search,
      schema: [index: [type: :atom, required: true]]
    }

    @search_results %Spark.Dsl.Section{
      name: :search_results,
      schema: [limit: [type: :pos_integer, required: true]]
    }

    use Spark.Dsl.Extension, sections: [@search, @search_results]
  end

  defmodule ExampleEntry do
    defstruct [:name, :type, :description, :allow_nil?, :public?, __spark_metadata__: nil]
  end

  defmodule ExampleExtension do
    @example %Spark.Dsl.Entity{
      name: :example,
      target: ExampleEntry,
      args: [:name, :type],
      schema: [
        name: [type: :atom, required: true],
        type: [type: :atom, required: true],
        description: [type: :string],
        allow_nil?: [type: :boolean],
        public?: [type: :boolean]
      ]
    }

    use Spark.Dsl.Extension, sections: [%Spark.Dsl.Section{name: :examples, entities: [@example]}]
  end

  @post """
  spark 1

  resource Ash.SparkFileTest.Blog.Post do
      domain Ash.SparkFileTest.Blog
      storage ets

      attributes do
          uuid_primary_key :id
          attribute :title, :string, public?: true, allow_nil?: false
      end

      actions do
          read :list
          create :publish, accept: [:title]
      end
  end
  """

  test "zero-argument helpers compile alongside bare resource directives" do
    source = """
    spark 1
    resource Example.Post do
        domain Example.Blog
        attributes do
            uuid_primary_key :id
            timestamps()
        end
    end
    """

    assert SparkFile.compile!([{"native.spark", source}]) =~ "timestamps()"
  end

  test "single-line section blocks compile every declaration in order" do
    grouped = """
    spark 1
    resource SparkExamples.GroupedInline.Post do
        storage embedded
        attributes do uuid_primary_key :id; attribute :title, :string end
        actions do
            read :list do
                description "List posts"
                filter expr(true)
            end
            create :publish do
                description "Publish a post"
                accept [:title]
            end
        end
    end
    """

    expanded = """
    spark 1
    resource SparkExamples.GroupedInline.Post do
        storage embedded
        attributes do
            uuid_primary_key :id
            attribute :title, :string
        end
        actions do
            read :list do
                description "List posts"
                filter expr(true)
            end
            create :publish do
                description "Publish a post"
                accept [:title]
            end
        end
    end
    """

    generated = SparkFile.compile!([{"grouped.spark", grouped}])
    assert generated == SparkFile.compile!([{"expanded.spark", expanded}])

    modules = Code.compile_string(generated, "generated_grouped_inline.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    resource = SparkExamples.GroupedInline.Post
    assert %{title: "A post"} = Ash.create!(resource, %{title: "A post"}, action: :publish)
    assert Ash.Resource.Info.action(resource, :list).description == "List posts"
  end

  test "keyword list values stay distinct from declaration blocks" do
    source = """
    spark 1
    resource SparkExamples.ExplicitDo.Post do
        storage embedded
        attributes do
            uuid_primary_key :id
            attribute :title, :string do
                public? true
                description "The title"
            end
            attribute :metadata, :term do
                default [do: (item, :other)]
            end
        end
        actions do
            action :greet do description "A greeting" end
            action :bye, description: "A farewell"
        end
    end
    """

    modules = Code.compile_string(SparkFile.compile!([{"explicit_do.spark", source}]))

    on_exit(fn ->
      Enum.each(modules, fn {module, _} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    resource = SparkExamples.ExplicitDo.Post

    assert %{description: "The title", public?: true} =
             Ash.Resource.Info.attribute(resource, :title)

    assert Ash.Resource.Info.action(resource, :greet).description == "A greeting"
    assert Ash.Resource.Info.action(resource, :bye).description == "A farewell"
    assert Ash.Resource.Info.attribute(resource, :metadata).default == [do: {:item, :other}]
  end

  test "extension entities use bare declarations while keyword data remains literal" do
    source = """
    spark 1
    resource SparkExamples.ExplicitDo.Ordered do
      storage embedded
      use_options extensions: [Ash.SparkFileTest.ExampleExtension]
      attributes do
        attribute :metadata, :term do
          default ["do": :literal, other: 42]
        end
      end
      examples do
        example :grouped, :string do
          description "Grouped"
          allow_nil? false
          public? true
        end
        example :inline, :string, description: "Inline", public?: true
      end
    end
    """

    modules = Code.compile_string(SparkFile.compile!([{"ordered_do.spark", source}]))
    on_exit(fn -> unload_modules(modules) end)

    resource = SparkExamples.ExplicitDo.Ordered

    assert [
             %{name: :grouped, description: "Grouped", allow_nil?: false, public?: true},
             %{name: :inline, description: "Inline", public?: true}
           ] = Spark.Dsl.Extension.get_entities(resource, [:examples])

    assert Ash.Resource.Info.attribute(resource, :metadata).default == [do: :literal, other: 42]
  end

  test "the parser underlines noncanonical declaration syntax in extension entities" do
    for {declaration, token, message} <- [
          {"example(:draft, :string)", "(", "write example declarations without parentheses"},
          {~s|example :draft, :string { description "draft" }|, "{",
           "write example blocks with 'do' and 'end'"},
          {~s|example :draft, :string, do: description("draft")|, "do",
           "write example blocks with 'do' and 'end'"},
          {"example :draft, :string, public?: true do end", "do",
           "put example options inside the 'do' block"},
          {"example :draft, :string do\n      description(\"draft\")\n    end", "(",
           "write the 'description' option without parentheses"}
        ] do
      source = """
      spark 1
      resource SparkExamples.ExtensionSyntax.Post do
        storage embedded
        use_options extensions: [Ash.SparkFileTest.ExampleExtension]
        examples do
          #{declaration}
        end
      end
      """

      assert [%{severity: :error, message: ^message, line: line, column: first, end_column: last}] =
               SparkFile.Diagnostics.check([{"extension_syntax.spark", source}])

      assert binary_part(Enum.at(String.split(source, "\n"), line - 1), first, last - first) ==
               token
    end
  end

  test "an inline block spelling with no declaration reports its source" do
    unfinished = """
    spark 1
    resource Example.Post do
        attributes do:
    end
    """

    assert_raise CompileError, ~r/expected a declaration after 'do:'/, fn ->
      SparkFile.compile!([{"unfinished.spark", unfinished}])
    end
  end

  test "native expression blocks can populate an option without consuming enclosing ends" do
    source = """
    spark 1
    resource SparkExamples.OptionExpressionBlock do
        storage embedded
        calculations do
            calculate :score, :integer, calculation: expr do
                if true do
                    6 + 1
                else
                    0
                end
            end
        end
        actions do
            read :expr do
                filter expr do
                    true
                end
            end
        end
    end
    """

    modules =
      [{"expr_block.spark", source}]
      |> SparkFile.compile!()
      |> Code.compile_string("generated_expr_block.ex")

    on_exit(fn -> unload_modules(modules) end)

    resource = SparkExamples.OptionExpressionBlock
    assert Ash.calculate!(resource, :score) == 7
    assert %{name: :expr} = Ash.Resource.Info.action(resource, :expr)
  end

  test "a spaced parenthesized value is still a tuple" do
    source = """
    spark 1
    resource Example.TupleValue do
        storage embedded
        attributes do
            attribute :value, {:array, :string}, default: ["one"]
            attribute :value_pair, :tuple, default: (1, 2)
        end
        changes do
            change (Example.Change, [enabled?: true])
        end
    end
    """

    generated = SparkFile.compile!([{"tuple_value.spark", source}])
    assert generated =~ "attribute(:value, {:array, :string}, default: [\"one\"])"
    assert generated =~ "attribute(:value_pair, :tuple, default: {1, 2})"
    assert generated =~ "change({Example.Change, enabled?: true})"
  end

  test "domain execution timeouts accept milliseconds" do
    source = """
    spark 1
    domain SparkExamples.ExecutionTimeout do
      execution do
        timeout 30000
      end
    end
    """

    [{"timeout.spark", source}]
    |> SparkFile.compile!()
    |> Code.compile_string("generated_execution_timeout.ex")

    domain = SparkExamples.ExecutionTimeout

    on_exit(fn ->
      :code.purge(domain)
      :code.delete(domain)
    end)

    assert Ash.Domain.Info.timeout(domain) == 30_000

    assert_raise CompileError,
                 ~r/replace :timer.seconds with an integer number of milliseconds/,
                 fn ->
                   SparkFile.compile!([
                     {"timeout.spark", String.replace(source, "30000", ":timer.seconds(30)")}
                   ])
                 end
  end

  test "section options run through the native Ash block" do
    domain = SparkExamples.OptionLists.ExecutionWithBlock

    source = """
    spark 1
    domain SparkExamples.OptionLists.ExecutionWithBlock do
      execution do
        timeout 1500
        trace_name "block"
      end
    end
    """

    [{"section_options.spark", source}]
    |> SparkFile.compile!()
    |> Code.compile_string("generated_section_options.ex")

    on_exit(fn ->
      :code.purge(domain)
      :code.delete(domain)
    end)

    assert Ash.Domain.Info.timeout(domain) == 1500
    assert Ash.Domain.Info.trace_name(domain) == "block"

    for section <- ["execution timeout: 1500", "execution(timeout: 1500)", "execution"] do
      invalid = "spark 1\ndomain #{inspect(domain)} do\n  #{section}\nend\n"

      assert_raise CompileError, ~r/write .*execution/, fn ->
        SparkFile.compile!([{"section_options.spark", invalid}])
      end
    end
  end

  test "repeated sections, self relationships and bare field names compile through native Ash" do
    source = """
    spark 1
    domain SparkExamples.Repeated.Blog do
        resources do
            resource SparkExamples.Repeated.Comment
        end
        resources do
            resource SparkExamples.Repeated.Post do
                namespace Posts
                define :list_posts, action: :read
            end
        end
    end
    resource SparkExamples.Repeated.Post do
        domain SparkExamples.Repeated.Blog
        storage ets
        use_options do primary_read_warning? false end
        use_options do validate_domain_inclusion? true end
        attributes do
            uuid_primary_key :uuid
        end
        attributes do
            create_timestamp :string
            attribute :title, :string, public?: true, allow_nil?: false
        end
        relationships do
            belongs_to :parent, __MODULE__, destination_attribute: :uuid
        end
        actions do defaults [:read] end
    end
    resource SparkExamples.Repeated.Comment do
        domain SparkExamples.Repeated.Blog
        storage ets
        attributes do uuid_primary_key :id end
    end
    """

    modules =
      [{"repeated.spark", source}]
      |> SparkFile.compile!()
      |> Code.compile_string("generated_repeated.ex")

    on_exit(fn -> unload_modules(modules) end)

    resource = SparkExamples.Repeated.Post
    assert Ash.Resource.Info.primary_key(resource) == [:uuid]
    assert Ash.Resource.Info.attribute(resource, :string).type == Ash.Type.UtcDatetimeUsec
    assert Ash.Resource.Info.attribute(resource, :title).type == Ash.Type.String
    assert Ash.Resource.Info.relationship(resource, :parent).destination == resource
    assert {:ok, []} = apply(SparkExamples.Repeated.Blog.Posts, :list_posts, [])
  end

  test "domain and storage directives work inside the optional dsl wrapper" do
    source = """
    spark 1
    resource SparkExamples.Wrapped.Post do
        dsl do
            domain SparkExamples.Wrapped.Blog
            storage :ets
            attributes do
                uuid_primary_key :id
            end
        end
        actions do defaults [:read] end
    end
    resource SparkExamples.Wrapped.Payload do
        dsl do
            domain nil
            storage :embedded
            attributes do
                attribute :title, :string, public?: true
            end
        end
    end
    """

    modules =
      [{"wrapped_directives.spark", source}]
      |> SparkFile.compile!()
      |> Code.compile_string("generated_wrapped_directives.ex")

    on_exit(fn -> unload_modules(modules) end)

    post = SparkExamples.Wrapped.Post
    blog = SparkExamples.Wrapped.Blog
    payload = SparkExamples.Wrapped.Payload

    assert Ash.Resource.Info.domain(post) == blog
    assert post in Ash.Domain.Info.resources(blog)
    assert Ash.Resource.Info.data_layer(post) == Ash.DataLayer.Ets
    assert Ash.Resource.Info.embedded?(payload)
    assert Ash.Resource.Info.domain(payload) == nil
    assert {:ok, %{title: "Spark"}} = Ash.Type.cast_input(payload, %{title: "Spark"})
  end

  test "wrapped embedded storage can omit the domain directive" do
    source = """
    spark 1
    resource Example.Embedded do
        dsl do
            storage :embedded
        end
    end
    """

    assert SparkFile.compile!([{"wrapped_embed.spark", source}]) =~
             "use Ash.Resource, domain: nil, data_layer: :embedded"
  end

  test "duplicate directives are still rejected across the outer and wrapped declarations" do
    for key <- ["domain", "storage"] do
      value = if key == "domain", do: "Example.Blog", else: "ets"

      source = """
      spark 1
      resource Example.Post do
          #{key} #{value}
          dsl do
              #{key} #{value}
          end
      end
      """

      error =
        assert_raise CompileError, fn ->
          SparkFile.compile!([{"duplicate_directives.spark", source}])
        end

      assert error.line == 5
      assert error.description == ~s|duplicate resource section "#{key}"|
    end
  end

  test "duplicate storage directives remain an error" do
    source = "spark 1\nresource Example.Post do\nstorage ets\nstorage simple\nend"

    assert_raise CompileError, ~r/duplicate resource section "storage"/, fn ->
      SparkFile.compile!([{"storage.spark", source}])
    end
  end

  test "do/end blocks accept comments and preserve braces inside values" do
    source = """
    spark 1
    resource Example.Post # The block opens on the next line.
    do
      domain Example
      attributes
      # Comments can separate the declaration and opener.
      do
        attribute :metadata, :map, default: %{marker: :end, message: "do end"}
      end
      actions do read :list do end end
    end
    """

    generated = SparkFile.compile!([{"post.spark", source}])
    assert generated =~ ~s(default: %{marker: :end, message: "do end"})
  end

  test "do/end diagnostics identify missing and mismatched terminators" do
    for {source, line, message} <- [
          {"spark 1\nresource Example.Post do\n domain Example", 2,
           "unclosed block; expected 'end'"},
          {"spark 1\nresource Example.Post do\n}", 3, "expected 'end', got '}'"},
          {"spark 1\nresource Example.Post {\nend", 3, "expected '}', got 'end'"},
          {"spark 1\nend", 2, "unexpected 'end'"}
        ] do
      error = assert_raise CompileError, fn -> SparkFile.compile!([{"post.spark", source}]) end
      assert {error.file, error.line, error.description} == {"post.spark", line, message}
    end
  end

  test "Ash compiles a generated resource and domain and runs the declared actions" do
    source = SparkFile.compile!([{"post.spark", @post}])
    modules = Code.compile_string(source, "generated_blog.ex")
    on_exit(fn -> unload_modules(modules) end)

    blog = Ash.SparkFileTest.Blog
    post = Ash.SparkFileTest.Blog.Post

    assert Ash.Domain.Info.resources(blog) == [post]

    assert {:error, %Ash.Error.Invalid{}} =
             post |> Ash.Changeset.for_create(:publish, %{}) |> Ash.create()

    published = post |> Ash.Changeset.for_create(:publish, %{title: "Hello"}) |> Ash.create!()

    assert is_binary(published.id)
    assert [%{title: "Hello"}] = post |> Ash.Query.for_read(:list) |> Ash.read!()
  end

  test "declared and generated write actions enforce their own accepted inputs" do
    source = """
    spark 1
    resource Ash.SparkFileTest.ActionInputs.Post do
      domain Ash.SparkFileTest.ActionInputs
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string
        attribute :body, :string
      end
      actions do
        default_accept [:title]
        defaults [:read, create: [:body]]
        create :publish do
          require_attributes [:title]
        end
      end
    end
    """

    resource = Ash.SparkFileTest.ActionInputs.Post
    modules = [{"action_inputs.spark", source}] |> SparkFile.compile!() |> Code.compile_string()

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(resource)
      unload_modules(modules)
    end)

    assert Ash.Resource.Info.action(resource, :publish).accept == [:title]
    assert Ash.Resource.Info.action(resource, :create).accept == [:body]
    assert {:error, %Ash.Error.Invalid{}} = Ash.create(resource, %{}, action: :publish)
    assert %{title: "Draft"} = Ash.create!(resource, %{title: "Draft"}, action: :publish)
    assert %{body: "Text"} = Ash.create!(resource, %{body: "Text"}, action: :create)
  end

  test "the generated domain collects resources across files and emits GraphQL DSL in both scopes" do
    domain = """
    spark 1
    domain Ash.SparkFileTest.Blog do
        graphql do
            queries do list Ash.SparkFileTest.Blog.Post, :posts, :list end
        end
    end
    """

    author = """
    spark 1
    resource Ash.SparkFileTest.Blog.Author do
        domain Ash.SparkFileTest.Blog
        attributes do uuid_primary_key :id end
        actions do read :list end
        graphql do type :author; queries do list :authors, :list end end
    end
    """

    sources = [{"domain.spark", domain}, {"post.spark", @post}, {"author.spark", author}]

    assert_raise CompileError, ~r/unknown (resource|domain) section 'graphql'/, fn ->
      SparkFile.compile!(sources)
    end

    if Code.ensure_loaded?(AshGraphql.Domain) && Code.ensure_loaded?(AshGraphql.Resource) do
      source = SparkFile.compile!(sources, extensions: graphql_providers())
      assert source =~ "use Ash.Domain, extensions: AshGraphql.Domain"
      assert source =~ "resource(Ash.SparkFileTest.Blog.Post)"
      assert source =~ "resource(Ash.SparkFileTest.Blog.Author)"
      assert source =~ "list(Ash.SparkFileTest.Blog.Post, :posts, :list)"
      assert source =~ "extensions: AshGraphql.Resource"
      assert source =~ "list(:authors, :list)"
    end
  end

  test "GraphQL fragments accept native queries, mutations and options" do
    fixture = Path.join([__DIR__, "fixtures", "graphql_posts.spark"])
    sources = [{fixture, File.read!(fixture)}]

    if Code.ensure_loaded?(AshGraphql.Domain) && Code.ensure_loaded?(AshGraphql.Resource) do
      generated = SparkFile.compile!(sources, extensions: graphql_providers())

      assert generated =~
               "use Spark.Dsl.Fragment, of: Ash.Domain, extensions: AshGraphql.Domain"

      assert generated =~
               "use Spark.Dsl.Fragment, of: Ash.Resource, extensions: AshGraphql.Resource"

      refute generated =~ "Ash.DataLayer.Simple"
      refute generated =~ "Ash.Resource.Dsl"
      assert generated =~ "fragments: [SparkExamples.GraphQL.BlogQueries]"

      assert generated =~
               "fragments: [SparkExamples.GraphQL.PostAPI, SparkExamples.GraphQL.PostMutations]"

      assert generated =~ "get(SparkExamples.GraphQL.Post, :post_by_id, :read)"
      assert generated =~ "list(:posts, :read, description: \"List all posts\")"
      assert generated =~ "create(:publish_post, :create)"
    else
      assert_raise CompileError, ~r/unknown (resource|domain) section 'graphql'/, fn ->
        SparkFile.compile!(sources)
      end
    end
  end

  defp graphql_providers, do: [resource: [AshGraphql.Resource], domain: [AshGraphql.Domain]]

  test "packages can contribute a natural section through a registered emitter" do
    source = """
    spark 1
    domain Ash.SparkFileTest.Search do
        dsl do
            search do index title end
            search_results do limit 30 end
        end
    end
    """

    sections = %{{:domain, "search"} => {__MODULE__, :search_section}}
    generated = SparkFile.compile!([{"blog.spark", source}], sections: sections)

    assert generated =~ "extensions: [Ash.SparkFileTest.SearchExtension]"
    assert generated =~ "search do"
    modules = Code.compile_string(generated, "generated_search.ex")
    on_exit(fn -> unload_modules(modules) end)

    assert Spark.Dsl.Extension.get_opt(Ash.SparkFileTest.Search, [:search], :index) == :title
    assert Spark.Dsl.Extension.get_opt(Ash.SparkFileTest.Search, [:search_results], :limit) == 30
  end

  test "duplicate extension sections are rejected across the DSL wrapper" do
    source = """
    spark 1
    domain Ash.SparkFileTest.Search do
        search do index title end
        dsl do
            search do index body end
        end
    end
    """

    sections = %{{:domain, "search"} => {__MODULE__, :search_section}}

    error =
      assert_raise CompileError, ~r/duplicate domain section "search"/, fn ->
        SparkFile.compile!([{"duplicates.spark", source}], sections: sections)
      end

    assert error.file == "duplicates.spark"
    assert error.line == 5
  end

  test "an unknown section reports the originating Spark file and line" do
    error =
      assert_raise CompileError, ~r/unknown resource section 'search'/, fn ->
        SparkFile.compile!([
          {"bad.spark", "spark 1\nresource Post do\ndomain Blog\nsearch do end\nend"}
        ])
      end

    assert error.file == "bad.spark"
    assert error.line == 4
  end

  test "the generation task preserves hand-written source files" do
    dir = Path.join(System.tmp_dir!(), "ash-spark-file-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    input = Path.join(dir, "post.spark")
    output = Path.join(dir, "generated.ex")
    File.write!(input, @post)
    args = ["--output", output, input]

    assert :ok = Mix.Tasks.Ash.Spark.Generate.run(args)
    generated = File.read!(output)
    assert SparkFile.generated?(generated)
    assert :ok = Mix.Tasks.Ash.Spark.Generate.run(args)
    assert File.read!(output) == generated

    File.write!(output, "# Written by hand\n")

    assert_raise Mix.Error, ~r/refusing to overwrite non-generated file/, fn ->
      Mix.Tasks.Ash.Spark.Generate.run(args)
    end

    assert File.read!(output) == "# Written by hand\n"
  end

  @tag :tmp_dir
  test "the Mix task applies configured extensions and bindings to generated resources", %{
    tmp_dir: dir
  } do
    config = [
      spark_file_extensions: [resource: [SearchExtension]],
      spark_file_bindings: %{"post_title" => &__MODULE__.configured_title/0}
    ]

    previous = Enum.map(config, fn {key, _value} -> {key, Application.fetch_env(:ash, key)} end)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:ash, key, value)
        {key, :error} -> Application.delete_env(:ash, key)
      end)
    end)

    Enum.each(config, fn {key, value} -> Application.put_env(:ash, key, value) end)

    input = Path.join(dir, "post.spark")
    output = Path.join(dir, "generated/post.ex")

    File.write!(input, """
    spark 1
    resource Ash.SparkFileTest.Configured.Post do
        domain Ash.SparkFileTest.Configured
        storage ets
        search do index title end
        attributes do
            uuid_primary_key :id
            attribute :title, :string, default: implementation(:post_title), allow_nil?: false
        end
        actions do defaults [read, create] end
    end
    """)

    task = "ash.spark.generate"
    Mix.Task.reenable(task)
    assert :ok = Mix.Task.run(task, ["--output", output, input])

    modules = Code.compile_file(output)
    on_exit(fn -> unload_modules(modules) end)

    post = Ash.SparkFileTest.Configured.Post
    assert Spark.Dsl.Extension.get_opt(post, [:search], :index) == :title
    assert %{title: "Configured title"} = Ash.create!(post, %{})
  end

  @tag :tmp_dir
  test "the Mix compiler recompiles updated Spark files and removes stale modules", %{
    tmp_dir: dir
  } do
    File.write!(Path.join(dir, "mix.exs"), """
    defmodule Ash.SparkFileTest.CompilerProject do
      use Mix.Project

      def project do
        [
          app: :spark_compiler_fixture,
          version: "0.0.0",
          compilers: [:ash_spark] ++ Mix.compilers(),
          ash: [spark_files: [sources: ["declarations/*.spark"], output: "lib/generated.ex"]]
        ]
      end
    end
    """)

    Mix.Project.in_project(:spark_compiler_fixture, dir, fn _ ->
      File.mkdir_p!("declarations")
      path = "declarations/post.spark"
      output = "lib/generated.ex"
      post = Ash.SparkFileTest.CompilerBlog.Post
      source = String.replace(@post, ".Blog", ".CompilerBlog")

      on_exit(fn ->
        unload_modules([{post, nil}, {Ash.SparkFileTest.CompilerBlog, nil}])
      end)

      File.write!(path, source)
      assert {:ok, _diagnostics} = compile_project()
      assert Ash.Resource.Info.attribute(post, :title)

      generated = File.read!(output)
      assert SparkFile.generated?(generated)
      assert {:noop, _diagnostics} = compile_project()
      assert File.read!(output) == generated

      invalid_prefix = ~s(    attribute :title, :string, description: "café 🍊", default: )
      invalid_token = "12invalid"

      File.write!(path, """
      spark 1
      resource Example.MixInvalid do
        attributes do
      #{invalid_prefix}#{invalid_token}
        end
      end
      """)

      second_path = "declarations/z_invalid.spark"
      File.write!(second_path, "spark 2")
      file = Path.expand(path)
      second_file = Path.expand(second_path)
      start_column = String.length(invalid_prefix) + 1
      end_column = start_column + String.length(invalid_token)

      {result, messages} = ExUnit.CaptureIO.with_io(:stderr, &compile_project/0)

      assert messages =~ ~s(unexpected token "12invalid")
      assert messages =~ "expected 'spark 1' at the start of the file"
      assert messages =~ "declarations/post.spark:4:#{start_column}"
      assert messages =~ "declarations/z_invalid.spark:1:1"

      assert {:error,
              [
                %Mix.Task.Compiler.Diagnostic{
                  file: ^file,
                  position: {4, ^start_column},
                  span: {4, ^end_column},
                  message: ~s(unexpected token "12invalid")
                },
                %Mix.Task.Compiler.Diagnostic{
                  file: ^second_file,
                  position: {1, 1},
                  span: {1, 6},
                  message: "expected 'spark 1' at the start of the file"
                }
              ]} = result

      assert File.read!(output) == generated
      assert Ash.Resource.Info.attribute(post, :title)

      File.rm!(second_path)
      File.write!(path, String.replace(source, "title", "headline"))
      assert {:ok, _diagnostics} = compile_project()
      assert Ash.Resource.Info.attribute(post, :headline)
      refute Ash.Resource.Info.attribute(post, :title)

      File.rm!(path)
      assert {:ok, _diagnostics} = compile_project()
      refute Code.ensure_loaded?(post)
      assert SparkFile.generated?(File.read!(output))
      refute File.read!(output) =~ "defmodule"
    end)
  end

  defp compile_project do
    for task <- ["compile", "compile.all", "compile.ash_spark", "compile.elixir", "compile.app"] do
      Mix.Task.reenable(task)
    end

    Mix.Task.run("compile", [
      "--no-deps-check",
      "--no-prune-code-paths",
      "--no-protocol-consolidation",
      "--no-app-loading",
      "--return-errors"
    ])
  end

  def configured_title, do: "Configured title"

  def search_section(%{children: [%{name: "index", arguments: [field]} = node]}) do
    {SearchExtension,
     quote do
       search do
         index(unquote(SparkFile.name!(node, field)))
       end
     end}
  end

  defp unload_modules(modules) do
    Enum.each(modules, fn {module, _binary} ->
      :code.purge(module)
      :code.delete(module)
    end)
  end
end
