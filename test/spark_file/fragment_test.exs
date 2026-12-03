# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.FragmentTest do
  use ExUnit.Case, async: false

  test "generated fragments merge through Spark before resources and domain interfaces compile" do
    consumers = """
    spark 1
    resource SparkExamples.Fragment.Post {
        domain SparkExamples.Fragment
        storage ets
        dsl {
            use_options { fragments [SparkExamples.Fragment.Fields] }
            actions {
                create publish { accept [title] }
            }
        }
    }
    domain SparkExamples.Fragment {
        dsl {
            use_options { fragments [SparkExamples.Fragment.Interface] }
            resources {
                resource SparkExamples.Fragment.Post {
                    define publish
                }
            }
        }
    }
    """

    fragments = """
    spark 1
    fragment SparkExamples.Fragment.Interface for domain {
        resources {
            resource SparkExamples.Fragment.Post {
                define read_posts, action: read
            }
        }
    }

    fragment SparkExamples.Fragment.Fields for resource {
        attributes {
            uuid_primary_key id
            attribute title, string, allow_nil?: false
            attribute status, atom, default: draft
        }
        actions { defaults [read] }
    }
    """

    modules =
      [{"consumers.spark", consumers}, {"fragments.spark", fragments}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_fragments.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    domain = SparkExamples.Fragment
    assert Ash.Domain.Info.resources(domain) == [SparkExamples.Fragment.Post]
    assert {:ok, %{status: :draft}} = apply(domain, :publish, [%{title: "Shared"}])
    assert {:ok, [%{title: "Shared"}]} = apply(domain, :read_posts, [])
  end

  test "fragments also attach to signal modules" do
    source = """
    spark 1

    signals SparkExamples.Fragment.Events {
        use_options { fragments [SparkExamples.Fragment.SharedEvents] }
    }

    fragment SparkExamples.Fragment.SharedEvents for signals {
        signals {
            signal published {
                argument title, string, allow_nil?: false
            }
        }
    }

    """

    modules =
      [{"fragments.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_fragment_hosts.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    assert %{name: :published} =
             Ash.Signals.Info.signal(SparkExamples.Fragment.Events, :published)
  end

  test "only known hosts can declare fragments" do
    assert_raise CompileError, ~r/expected 'fragment ModuleName for/, fn ->
      Ash.SparkFile.compile!([{"bad.spark", "spark 1\nfragment Bad for custom {}"}])
    end
  end
end
