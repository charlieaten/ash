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
