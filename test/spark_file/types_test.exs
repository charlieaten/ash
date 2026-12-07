# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.TypesTest do
  use ExUnit.Case, async: false

  test "declared enums and constrained new types validate inputs through Ash" do
    fixture = Path.join([__DIR__, "fixtures", "named_types.spark"])

    modules =
      [{fixture, File.read!(fixture)}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_types.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    enum = SparkExamples.Types.Status

    assert apply(enum, :values, []) == [
             :draft,
             "awaiting review",
             enum,
             :published,
             :"ready-to-publish"
           ]

    assert apply(enum, :label, [enum]) == "Legacy status"

    assert apply(enum, :details, [:published]) == %{
             label: "Published post",
             description: "Shown publicly"
           }

    assert apply(enum, :label, [:"ready-to-publish"]) == "Ready to publish"

    resource = SparkExamples.Types.Post
    cast = fn input -> resource |> Ash.Changeset.for_create(:publish, input) |> Ash.create() end

    assert {:error, %Ash.Error.Invalid{}} = cast.(%{title: "a"})
    assert {:error, %Ash.Error.Invalid{}} = cast.(%{title: "Hello", status: "mystery"})

    assert {:ok, %{title: "Hello", status: :published, tags: ["news"]}} =
             cast.(%{title: "Hello", status: "PUBLISHED", tags: ["news"]})

    assert {:ok, %{status: :"ready-to-publish"}} =
             cast.(%{title: "Hello", status: "ready-to-publish"})

    assert {:ok, %{status: :draft}} = cast.(%{title: "Hello"})

    assert {:ok, %{status: "awaiting review"}} =
             cast.(%{title: "Hello", status: "AWAITING REVIEW"})

    assert {:ok, %{status: ^enum}} = cast.(%{title: "Hello", status: Atom.to_string(enum)})
  end

  test "duration lists use Ash's native constraints during record creation" do
    source = """
    spark 1
    resource SparkExamples.Types.Durations.Record do
      domain SparkExamples.Types.Durations
      storage ets
      ets do private? true end
      attributes do
        uuid_primary_key :id
        attribute :elapsed, :duration do
          constraints [signs: [:positive, :zero], units: [:hour, :minute]]
        end
      end
      actions do defaults [create: [:elapsed]] end
    end
    """

    modules =
      [{"duration_lists.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string()

    on_exit(fn ->
      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    resource = SparkExamples.Types.Durations.Record

    {:ok, constraints} =
      Ash.Type.init(Ash.Type.Duration, signs: [:positive, :zero], units: [:hour, :minute])

    elapsed = %Duration{hour: 1, minute: 65}
    assert {:ok, expected} = Ash.Type.apply_constraints(Ash.Type.Duration, elapsed, constraints)
    assert expected == %Duration{hour: 2, minute: 5}
    assert {:ok, %{elapsed: ^expected}} = Ash.create(resource, %{elapsed: elapsed})

    negative = %Duration{minute: -5}
    assert {:error, _} = Ash.Type.apply_constraints(Ash.Type.Duration, negative, constraints)
    assert {:error, %Ash.Error.Invalid{}} = Ash.create(resource, %{elapsed: negative})
  end

  test "types declared later can be used in typed structs and new type constraints" do
    source = """
    spark 1
    typed_struct SparkExamples.Types.Envelope do
        typed_struct do
            field :payload, SparkExamples.Types.Payload, allow_nil?: false
        end
    end
    new_type SparkExamples.Types.Payload do
        subtype_of :union
        constraints [types: [label: [type: SparkExamples.Types.Label]]]
    end
    typed_struct SparkExamples.Types.Label do
        typed_struct do
            field :title, :string, allow_nil?: false
        end
    end
    """

    modules =
      [{"type_order.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_type_order.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    envelope = SparkExamples.Types.Envelope
    payload = %Ash.Union{type: :label, value: %{title: "Hello"}}

    assert %{payload: %Ash.Union{type: :label, value: %{title: "Hello"}}} =
             apply(envelope, :new!, [%{payload: payload}])
  end

  test "Ash casts arrays of typed maps and union arms declared in Spark" do
    source = """
    spark 1
    typed_struct SparkExamples.Types.Nested do
      typed_struct do
        field :details, {:array, :map}, constraints: [
          items: [fields: [name: [type: :string, allow_nil?: false, constraints: [min_length: 2]]]]
        ]
        field :choice, :union, constraints: [
          types: [count: [type: :integer, constraints: [min: 0]]]
        ]
      end
    end
    """

    sources = [{"nested.spark", source}]
    assert [] = Ash.SparkFile.Diagnostics.check(sources)

    type = SparkExamples.Types.Nested

    on_exit(fn ->
      :code.purge(type)
      :code.delete(type)
    end)

    assert {:ok, %{details: [%{name: "Hi"}], choice: %Ash.Union{type: :count, value: 2}}} =
             apply(type, :new, [%{details: [%{"name" => "Hi"}], choice: "2"}])

    assert {:error, _} = apply(type, :new, [%{details: [%{"name" => "H"}], choice: 2}])
    assert {:error, _} = apply(type, :new, [%{details: [%{"name" => "Hi"}], choice: -1}])
  end

  test "embedded resources and declarative types can be composed across file order" do
    fixture = Path.join([__DIR__, "fixtures", "embedded_types.spark"])
    generated = Ash.SparkFile.compile!([{fixture, File.read!(fixture)}])

    modules = Code.compile_string(generated, "generated_embedded_types.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    article = SparkExamples.Composed.Article
    summary = SparkExamples.Composed.Summary

    assert Ash.Resource.Info.embedded?(summary)
    assert Ash.Resource.Info.domain(summary) == nil
    assert Ash.Domain.Info.resources(SparkExamples.Composed) == [article]

    assert {:error, %Ash.Error.Invalid{}} =
             Ash.create(article, %{wrapper: %{summary: %{title: "X"}}})

    assert {:ok, %{wrapper: %{summary: %{__struct__: ^summary, title: "Spark"}}}} =
             Ash.create(article, %{wrapper: %{summary: %{title: "Spark"}}})
  end

  test "inline options preserve literal lists in types and resources" do
    source = """
    spark 1
    new_type SparkExamples.KeywordOptions.Label subtype_of: :string, constraints: [min_length: 2]
    enum SparkExamples.KeywordOptions.State values: [:draft, :published]

    resource SparkExamples.KeywordOptions.Post do
        use_options data_layer: embedded, primary_read_warning?: false
        attributes do
            attribute :title, SparkExamples.KeywordOptions.Label, public?: true
            attribute :state, SparkExamples.KeywordOptions.State, default: :draft
        end
    end
    """

    modules = Ash.SparkFile.compile!([{"keyword_options.spark", source}]) |> Code.compile_string()

    on_exit(fn ->
      Enum.each(modules, fn {module, _} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    post = SparkExamples.KeywordOptions.Post
    assert Ash.Resource.Info.embedded?(post)
    assert {:error, %Ash.Error.Invalid{}} = Ash.create(post, %{title: "A"})
    assert {:ok, %{title: "Ash", state: :draft}} = Ash.create(post, %{title: "Ash"})
  end

  test "module names in defaults are values, while default structs still order modules" do
    source = """
    spark 1
    resource SparkExamples.DefaultDependencies.Entry do
        storage embedded
        attributes do
            attribute :metadata, :map, default: %{
                owner: SparkExamples.DefaultDependencies.Entry,
                snapshot: %SparkExamples.DefaultDependencies.Snapshot{label: "cached"}
            }
        end
    end

    resource SparkExamples.DefaultDependencies.Snapshot do
        storage embedded
        attributes do
            attribute :label, :string
            attribute :owner, :atom do
                default SparkExamples.DefaultDependencies.Entry
            end
        end
    end
    """

    modules =
      [{"module_defaults.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_module_defaults.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    entry = SparkExamples.DefaultDependencies.Entry
    snapshot = SparkExamples.DefaultDependencies.Snapshot

    assert %{metadata: %{owner: ^entry, snapshot: %{__struct__: ^snapshot, label: "cached"}}} =
             Ash.create!(entry)

    assert %{owner: ^entry} = Ash.create!(snapshot)
  end

  test "a nonembedded data layer option still requires a domain declaration" do
    source = """
    spark 1
    resource Example.WithoutDomain do
        use_options do data_layer Ash.DataLayer.Ets end
    end
    """

    error =
      assert_raise CompileError, ~r/resource must declare its domain/, fn ->
        Ash.SparkFile.compile!([{"missing_domain.spark", source}])
      end

    assert error.file == "missing_domain.spark"
    assert error.line == 2
  end

  test "lazy initialization allows a declarative recursive union" do
    fixture = Path.join([__DIR__, "fixtures", "recursive_types.spark"])

    modules =
      [{fixture, File.read!(fixture)}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_recursive_type.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    type = SparkExamples.Types.Tree
    branch = SparkExamples.Types.Branch
    leaf = %Ash.Union{type: :leaf, value: 3}
    constraints = Ash.Type.NewType.constraints(type, [])

    assert constraints[:types][:branch][:type] == branch

    assert Spark.Dsl.Extension.get_entities(branch, [:typed_struct]) |> Enum.map(& &1.type) ==
             [type, {:array, type}]

    assert {:ok, ^leaf} = Ash.Type.cast_input(type, leaf, constraints)

    input = %Ash.Union{type: :branch, value: %{child: leaf, children: [leaf]}}

    assert {:ok, %Ash.Union{type: :branch, value: %{__struct__: ^branch, child: ^leaf}} = nested} =
             Ash.Type.cast_input(type, input, constraints)

    assert nested.value.children == [leaf]
    assert {:ok, stored} = Ash.Type.dump_to_native(type, nested, constraints)
    assert {:ok, ^nested} = Ash.Type.cast_stored(type, stored, constraints)

    resource = SparkExamples.Types.RecursiveRecord
    assert {:ok, %{id: id, payload: ^nested}} = Ash.create(resource, %{payload: input})
    assert %{payload: ^nested} = Ash.get!(resource, id)

    invalid = put_in(input.value.children, List.duplicate(leaf, 4))
    assert {:error, _} = Ash.Type.cast_input(type, invalid, constraints)
    assert {:error, %Ash.Error.Invalid{}} = Ash.create(resource, %{payload: invalid})
  end

  test "forward resource struct defaults compile across resources, fragments, and typed structs" do
    catalog_source = """
    spark 1
    resource SparkExamples.ResourceStructs.Catalog do
      domain SparkExamples.ResourceStructs
      storage ets
      use_options fragments: [SparkExamples.ResourceStructs.Representative]
      attributes do uuid_primary_key :id end
      actions do defaults [:read, create: []] end
      relationships do has_many :products, SparkExamples.ResourceStructs.Product end
    end

    fragment SparkExamples.ResourceStructs.Representative for resource do
      attributes do
        attribute :representative, :struct,
          constraints: [instance_of: SparkExamples.ResourceStructs.Product],
          default: struct(SparkExamples.ResourceStructs.Product, %{label: "Default product"})
      end
    end

    typed_struct SparkExamples.ResourceStructs.Preview do
      typed_struct do
        field :featured, :struct,
          constraints: [instance_of: SparkExamples.ResourceStructs.Product],
          default: struct(SparkExamples.ResourceStructs.Product, %{label: "Preview"})
      end
    end
    """

    product_source = """
    spark 1
    resource SparkExamples.ResourceStructs.Product do
      domain SparkExamples.ResourceStructs
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :label, :string, public?: true
      end
      actions do defaults [:read, create: [:catalog_id, :label]] end
      relationships do belongs_to :catalog, SparkExamples.ResourceStructs.Catalog end
    end
    """

    modules =
      [{"catalog.spark", catalog_source}, {"product.spark", product_source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_resource_structs.ex")

    on_exit(fn ->
      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    catalog_resource = SparkExamples.ResourceStructs.Catalog
    product_resource = SparkExamples.ResourceStructs.Product
    preview_type = SparkExamples.ResourceStructs.Preview

    catalog = Ash.create!(catalog_resource)
    assert catalog.representative == struct(product_resource, label: "Default product")

    assert {:ok, %{featured: %{__struct__: ^product_resource, label: "Preview"}}} =
             Ash.Type.cast_input(preview_type, %{})

    product = Ash.create!(product_resource, %{catalog_id: catalog.id, label: "Stored product"})
    product_id = product.id
    catalog_id = catalog.id
    assert %{products: [%{id: ^product_id}]} = Ash.load!(catalog, :products)
    assert %{catalog: %{id: ^catalog_id}} = Ash.load!(product, :catalog)
  end

  test "a cycle between eagerly initialized types reports the participating declarations" do
    source = """
    spark 1
    new_type A do subtype_of B end
    new_type B do subtype_of A end
    """

    error =
      assert_raise CompileError, ~r/cannot order dependent types: A, B/, fn ->
        Ash.SparkFile.compile!([{"cycle.spark", source}])
      end

    assert error.file == "cycle.spark"
    assert error.line == 2
  end

  test "lazy initialization rejects cycles consisting of subtype aliases" do
    left = "spark 1\nnew_type A do subtype_of B; lazy_init? true end"
    right = "spark 1\nnew_type B do subtype_of A; lazy_init? true end"

    error =
      assert_raise CompileError, ~r/cyclic new-type subtypes: A, B/, fn ->
        Ash.SparkFile.compile!([{"a.spark", left}, {"b.spark", right}])
      end

    assert error.file == "a.spark"
    assert error.line == 2
  end

  test "an embedded data layer inherited through Spark fragments orders the resource as a type" do
    source = """
    spark 1
    typed_struct SparkExamples.Types.InheritedWrapper do
        typed_struct do
            field :body, SparkExamples.Types.InheritedBody
        end
    end

    resource SparkExamples.Types.InheritedBody do
        use_options fragments: [SparkExamples.Types.BodyOptions]
    end

    fragment SparkExamples.Types.BodyOptions for resource do
        use_options fragments: [SparkExamples.Types.EmbeddedFields]
    end

    fragment SparkExamples.Types.EmbeddedFields for resource do
        use_options data_layer: embedded
        attributes do
            attribute :title, :string, public?: true
        end
    end
    """

    modules =
      [{"inherited_embed.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_inherited_embed.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    resource = SparkExamples.Types.InheritedBody
    assert Ash.Resource.Info.embedded?(resource)
    assert Ash.Resource.Info.domain(resource) == nil

    assert {:ok, %{body: %{__struct__: ^resource, title: "Spark"}}} =
             Ash.Type.cast_input(SparkExamples.Types.InheritedWrapper, %{body: %{title: "Spark"}})
  end

  test "an embedded data layer can come from an already compiled Elixir fragment" do
    fragment =
      Code.compile_string("""
      defmodule SparkExamples.Types.NativeEmbeddedFragment do
        use Spark.Dsl.Fragment, of: Ash.Resource, data_layer: :embedded

        attributes do
          attribute :name, :string, public?: true
        end
      end
      """)

    source = """
    spark 1
    resource SparkExamples.Types.NativeEmbeddedConsumer do
        use_options fragments: [SparkExamples.Types.NativeEmbeddedFragment]
    end
    """

    on_exit(fn ->
      Enum.each(
        [SparkExamples.Types.NativeEmbeddedConsumer | Keyword.keys(fragment)],
        fn module ->
          :code.purge(module)
          :code.delete(module)
        end
      )
    end)

    [{"native_fragment.spark", source}]
    |> Ash.SparkFile.compile!()
    |> Code.compile_string("generated_native_fragment.ex")

    resource = SparkExamples.Types.NativeEmbeddedConsumer
    assert Ash.Resource.Info.embedded?(resource)
    assert {:ok, %{name: "Native"}} = Ash.Type.cast_input(resource, %{"name" => "Native"})
  end

  test "typed struct field conflicts are located across nested fragments" do
    host = """
    spark 1
    typed_struct SparkExamples.ConflictingFields.Receipt do
      use_options fragments: [SparkExamples.ConflictingFields.Shared]
      typed_struct do
        field :value, :integer, default: 1
      end
    end
    """

    fragments = """
    spark 1
    fragment SparkExamples.ConflictingFields.Shared for typed_struct do
      use_options fragments: [SparkExamples.ConflictingFields.Nested]
      typed_struct do field :__struct__, :string end
    end
    fragment SparkExamples.ConflictingFields.Nested for typed_struct do
      typed_struct do field :value, :string end
    end
    """

    sources = [{"receipt.spark", host}, {"shared.spark", fragments}]
    diagnostics = Ash.SparkFile.Diagnostics.check(sources)

    assert Enum.map(diagnostics, fn diagnostic ->
             %{file: file, line: line, column: first, end_column: last, severity: :error} =
               diagnostic

             text = sources |> List.keyfind(file, 0) |> elem(1) |> String.split("\n")
             token = binary_part(Enum.at(text, line - 1), first, last - first)
             {file, token, diagnostic.message}
           end) == [
             {"receipt.spark", ":value",
              ~s(Typed struct field "value" is declared more than once.)},
             {"shared.spark", ":__struct__", "`__struct__` is reserved for the struct itself."},
             {"shared.spark", ":value",
              ~s(Typed struct field "value" is declared more than once.)}
           ]
  end

  defmodule CompiledTypedFields do
    use Spark.Dsl.Fragment, of: Ash.TypedStruct

    typed_struct do
      field :serial, :string
    end
  end

  test "a compiled fragment field points to its attachment when it conflicts" do
    source = """
    spark 1
    typed_struct SparkExamples.CompiledConflict.Receipt do
      use_options fragments: [#{inspect(CompiledTypedFields)}]
      typed_struct do field :serial, :integer end
    end
    """

    assert [attachment, field] = Ash.SparkFile.Diagnostics.check([{"receipt.spark", source}])

    for {diagnostic, token} <- [{attachment, inspect(CompiledTypedFields)}, {field, ":serial"}] do
      line = Enum.at(String.split(source, "\n"), diagnostic.line - 1)

      assert binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column) ==
               token

      assert diagnostic.message =~ ~s(Typed struct field "serial" is declared more than once.)
    end
  end

  test "rejects duplicate named type options inside a block" do
    source = """
    spark 1
    new_type Example.Title do
        subtype_of :string
        subtype_of :integer
    end
    """

    assert_raise CompileError, ~r/duplicate new_type option/, fn ->
      Ash.SparkFile.compile!([{"types.spark", source}])
    end
  end

  test "declarations missing a required type option identify the Spark source" do
    error =
      assert_raise CompileError, ~r/new_type requires a 'subtype_of' option/, fn ->
        Ash.SparkFile.compile!([{"types.spark", "spark 1\nnew_type Missing do end"}])
      end

    assert error.file == "types.spark"
    assert error.line == 2
  end
end
