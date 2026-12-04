# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.TypesTest do
  use ExUnit.Case, async: false

  test "declared enums and constrained new types validate inputs through Ash" do
    source = """
    spark 1
    resource SparkExamples.Types.Post {
        domain SparkExamples.Types
        storage ets
        dsl {
            attributes {
                uuid_primary_key id
                attribute status, SparkExamples.Types.Status, default: draft
                attribute title, SparkExamples.Types.Title, allow_nil?: false
                attribute tags, (array, string)
            }
            actions {
                defaults [read]
                create publish { accept [status, title, tags] }
            }
        }
    }
    enum SparkExamples.Types.Status {
        values [
            draft,
            published: [label: "Published post", description: "Shown publicly"],
            :"ready-to-publish": [label: "Ready to publish"]
        ]
    }
    new_type SparkExamples.Types.Title {
        subtype_of string
        constraints [min_length: 3, max_length: 50]
    }
    """

    modules =
      [{"types.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_types.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    enum = SparkExamples.Types.Status
    assert apply(enum, :values, []) == [:draft, :published, :"ready-to-publish"]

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
  end

  test "types declared later can be used in typed structs and new type constraints" do
    source = """
    spark 1
    typed_struct SparkExamples.Types.Envelope {
        typed_struct {
            field payload, SparkExamples.Types.Payload, allow_nil?: false
        }
    }
    new_type SparkExamples.Types.Payload {
        subtype_of union
        constraints [types: [label: [type: SparkExamples.Types.Label]]]
    }
    typed_struct SparkExamples.Types.Label {
        typed_struct {
            field title, string, allow_nil?: false
        }
    }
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

  test "a nonembedded data layer option still requires a domain declaration" do
    source = """
    spark 1
    resource Example.WithoutDomain {
        use_options { data_layer Ash.DataLayer.Ets }
    }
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

  test "a cycle between eagerly initialized types reports the participating declarations" do
    source = """
    spark 1
    new_type A { subtype_of B }
    new_type B { subtype_of A }
    """

    error =
      assert_raise CompileError, ~r/cannot order dependent types: A, B/, fn ->
        Ash.SparkFile.compile!([{"cycle.spark", source}])
      end

    assert error.file == "cycle.spark"
    assert error.line == 2
  end

  test "lazy initialization rejects cycles consisting of subtype aliases" do
    left = "spark 1\nnew_type A { subtype_of B; lazy_init? true }"
    right = "spark 1\nnew_type B { subtype_of A; lazy_init? true }"

    error =
      assert_raise CompileError, ~r/cyclic new-type subtypes: A, B/, fn ->
        Ash.SparkFile.compile!([{"a.spark", left}, {"b.spark", right}])
      end

    assert error.file == "a.spark"
    assert error.line == 2
  end

  test "declarations missing a required type option identify the Spark source" do
    error =
      assert_raise CompileError, ~r/new_type requires a 'subtype_of' option/, fn ->
        Ash.SparkFile.compile!([{"types.spark", "spark 1\nnew_type Missing {}"}])
      end

    assert error.file == "types.spark"
    assert error.line == 2
  end
end
