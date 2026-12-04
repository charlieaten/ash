# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.DeclarationsTest do
  use ExUnit.Case, async: false

  defmodule Stamp do
    use Ash.Resource.Change

    def change(changeset, _opts, _context) do
      Ash.Changeset.force_change_attribute(changeset, :status, "published")
    end
  end

  defmodule RankingOptions do
    @ranking %Spark.Dsl.Section{
      name: :ranking,
      schema: [threshold: [type: :non_neg_integer, required: true]]
    }

    use Spark.Dsl.Extension, sections: [@ranking]
  end

  test "schema discovery uses explicitly selected extensions before lowering any sections" do
    source = """
    spark 1
    resource SparkExamples.Declarations.Ranked {
        domain SparkExamples.Declarations.Ranking
        storage ets
        ranking { threshold 10 }
        attributes { uuid_primary_key id }
        actions { defaults [read] }
        use_options { extensions [Ash.SparkFile.DeclarationsTest.RankingOptions] }
    }
    """

    modules =
      [{"ranking.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_ranking.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    assert Spark.Dsl.Extension.get_opt(SparkExamples.Declarations.Ranked, [:ranking], :threshold) ==
             10
  end

  test "project extensions enable natural sections only for the resources that declare them" do
    source = """
    spark 1
    resource SparkExamples.Declarations.Featured {
        domain SparkExamples.Declarations.ExtensionDomain
        storage ets
        attributes { id uuid primary_key }
        ranking { threshold 12 }
        actions { defaults [read] }
    }
    resource SparkExamples.Declarations.Unranked {
        domain SparkExamples.Declarations.ExtensionDomain
        attributes { id uuid primary_key }
        actions { defaults [read] }
    }
    """

    modules =
      [{"featured.spark", source}]
      |> Ash.SparkFile.compile!(extensions: [resource: [RankingOptions]])
      |> Code.compile_string("generated_featured.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    featured = SparkExamples.Declarations.Featured
    assert Spark.Dsl.Extension.get_opt(featured, [:ranking], :threshold) == 12
    assert RankingOptions in Spark.extensions(featured)
    refute RankingOptions in Spark.extensions(SparkExamples.Declarations.Unranked)
  end

  test "native Ash forms and Spark shorthands can share one resource" do
    source = """
    spark 1
    domain SparkExamples.Declarations.Native {
        execution { timeout 5000 }
        resources {
            resource SparkExamples.Declarations.Native.Post {
                define publish, action: publish
            }
        }
    }
    resource SparkExamples.Declarations.Native.Post {
        domain SparkExamples.Declarations.Native
        storage ets
        attributes {
            id uuid primary_key
            attribute title, string, public?: true, allow_nil?: false
            attribute status, string, default: "draft"
            attribute secret, string, public?: true, default: "internal"
        }
        actions {
            create publish accepts [title] {
                primary
                validate present(title)
                change implementation("posts:stamp")
            }
            read list {
                primary? true
                pagination { offset? true }
            }
        }
        policies {
            policy always() { authorize_if always() }
        }
        field_policies {
            field_policy :* { authorize_if always() }
            field_policy secret { forbid_if always() }
        }
        calculations {
            calculate published, boolean, expr(status == "published")
        }
    }
    """

    modules =
      [{"native.spark", source}]
      |> Ash.SparkFile.compile!(bindings: %{"posts:stamp" => Stamp})
      |> Code.compile_string("generated_native.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    domain = SparkExamples.Declarations.Native
    resource = SparkExamples.Declarations.Native.Post

    assert {:ok, %{status: "published"}} = apply(domain, :publish, [%{title: "Native"}])

    query = Ash.Query.for_read(resource, :list)

    assert %Ash.Page.Offset{results: [%{title: "Native", secret: %Ash.ForbiddenField{}}]} =
             Ash.read!(query, page: [limit: 1], authorize?: true)

    assert %Ash.Resource.Actions.Read{pagination: %{offset?: true}} =
             Ash.Resource.Info.action(resource, :list)

    assert Ash.Policy.Authorizer in Ash.Resource.Info.authorizers(resource)
  end

  test "generated resources can join a domain that is authored in Elixir" do
    spark = """
    spark 1
    resource SparkExamples.Declarations.External.Post {
        domain SparkExamples.Declarations.External external
        storage ets
        attributes {
            id uuid primary_key
            attribute title, string, allow_nil?: false
        }
        actions { defaults [read, create: [title]] }
    }
    """

    existing = """
    defmodule SparkExamples.Declarations.External do
      use Ash.Domain, validate_config_inclusion?: false

      resources do
        resource SparkExamples.Declarations.External.Post do
          define :add, action: :create
        end
      end
    end
    """

    generated = Ash.SparkFile.compile!([{"external.spark", spark}])
    refute generated =~ "defmodule SparkExamples.Declarations.External do"

    modules = Code.compile_string(generated <> "\n" <> existing, "generated_external.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    domain = SparkExamples.Declarations.External
    assert Ash.Resource.Info.domain(SparkExamples.Declarations.External.Post) == domain
    assert {:ok, %{title: "Shared"}} = apply(domain, :add, [%{title: "Shared"}])
  end

  test "data layer sections cannot silently contradict explicit resource storage" do
    source = """
    spark 1
    resource SparkExamples.Declarations.Conflicting {
        domain SparkExamples.Declarations
        storage ets
        dsl {
            mnesia { table inconsistent }
        }
    }
    """

    error =
      assert_raise CompileError, ~r/conflicting data_layer options/, fn ->
        Ash.SparkFile.compile!([{"conflicting.spark", source}])
      end

    assert error.file == "conflicting.spark"
    assert error.line == 6
  end

  test "core sections compile with typed options and named host implementations" do
    source = """
    spark 1
    resource SparkExamples.Declarations.Post {
        domain SparkExamples.Declarations
        storage ets
        dsl {
            attributes {
                uuid_primary_key id
                attribute title, string, constraints: [min_length: 2, match: regex("^[A-Z]")] {
                    allow_nil? false
                }
                attribute status, string, default: "draft"
            }
            actions {
                defaults [read]
                create publish {
                    accept [title]
                    validate present([title, status], at_least: 1)
                    change implementation(stamp)
                }
            }
            calculations {
                calculate published, boolean, expr(status != "draft")
            }
        }
    }
    domain SparkExamples.Declarations {
        dsl {
            domain {
                description "Posts from Spark files"
            }
            resources {
                resource SparkExamples.Declarations.Post {
                    define publish, action: publish
                }
            }
        }
    }
    reactor SparkExamples.Declarations.Publish {
        input title
        ash {
            default_domain SparkExamples.Declarations
        }
        create create_post, SparkExamples.Declarations.Post, publish {
            inputs %{title: input(title)}
        }
        return create_post
    }
    """

    generated =
      Ash.SparkFile.compile!([{"declarations.spark", source}], bindings: %{"stamp" => Stamp})

    modules = Code.compile_string(generated, "generated_declarations.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    domain = SparkExamples.Declarations
    resource = SparkExamples.Declarations.Post

    assert Ash.Domain.Info.resources(domain) == [resource]
    assert Ash.Domain.Info.description(domain) == "Posts from Spark files"
    assert {:error, %Ash.Error.Invalid{}} = apply(domain, :publish, [%{title: "x"}])
    assert {:ok, record} = apply(domain, :publish, [%{title: "Spark"}])
    assert record.status == "published"
    assert Ash.load!(record, :published).published

    assert {:ok, %{title: "From Reactor", status: "published"}} =
             Reactor.run(SparkExamples.Declarations.Publish, %{title: "From Reactor"})
  end

  test "generates typed structs, signals, and embedded resources" do
    source = """
    spark 1
    typed_struct SparkExamples.Declarations.Label {
        typed_struct {
            field value, string, allow_nil?: false
        }
    }
    signals SparkExamples.Declarations.Events {
        signals {
            signal liked {
                argument comment_id, uuid, allow_nil?: false
            }
        }
    }
    resource SparkExamples.Declarations.Embed {
        storage embedded
        dsl {
            attributes {
                attribute label, SparkExamples.Declarations.Label
            }
        }
    }
    """

    modules =
      [{"other.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_other.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    assert %{value: "Spark"} = apply(SparkExamples.Declarations.Label, :new!, [%{value: "Spark"}])
    assert Ash.Resource.Info.embedded?(SparkExamples.Declarations.Embed)

    assert Ash.Resource.Info.attribute(SparkExamples.Declarations.Embed, :label).type ==
             SparkExamples.Declarations.Label
  end

  test "an unbound implementation reports its Spark source" do
    source = """
    spark 1
    resource Post {
      domain Blog
      dsl {
        actions {
          create publish { change implementation(stamp) }
        }
      }
    }
    """

    error =
      assert_raise CompileError, ~r/no implementation bound for 'stamp'/, fn ->
        Ash.SparkFile.compile!([{"bindings.spark", source}])
      end

    assert error.file == "bindings.spark"
    assert error.line == 6
  end
end
