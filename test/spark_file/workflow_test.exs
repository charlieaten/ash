# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.WorkflowTest do
  use ExUnit.Case, async: false

  test "wildcard actions, pipelines, signals, and a core notifier compose through Ash" do
    source = """
    spark 1
    signals SparkExamples.Workflow.Events {
        signals {
            signal published {
                phase after_action
                argument article_id, uuid, allow_nil?: false
                argument title, string, allow_nil?: false
            }
        }
    }
    resource SparkExamples.Workflow.Article {
        domain SparkExamples.Workflow
        storage ets
        attributes {
            uuid_primary_key id
            attribute title, string, allow_nil?: false, public?: true
            attribute state, atom, default: draft
        }
        pipelines {
            pipeline stamp {
                validate present(title)
                change set_attribute(state, :published)
            }
        }
        actions {
            defaults [read]
            create publish {
                accept :*
                pipe_through [stamp]
                emit SparkExamples.Workflow.Events, published, fields: [article_id: id, title: title]
            }
        }
        pub_sub {
            module Ash.SparkFile.WorkflowTest.PubSub
            prefix "posts"
            publish publish, ["article", :id]
        }
    }
    resource SparkExamples.Workflow.Log {
        domain SparkExamples.Workflow
        storage ets
        attributes {
            uuid_primary_key id
            attribute article_id, uuid, public?: true
            attribute title, string, public?: true
        }
        signals_in {
            from SparkExamples.Workflow.Events {
                on published, record
            }
        }
        actions {
            defaults [read, create: :*]
            create record { accept [:*] }
        }
    }
    """

    modules =
      [{"workflow.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_workflow.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    result =
      SparkExamples.Workflow.Article
      |> Ash.Changeset.for_create(:publish, %{title: "Spark"})
      |> Ash.create!()

    assert %{state: :published, id: id} = result
    topic = "posts:article:#{id}"
    assert_receive {:broadcast, ^topic, "publish", %{data: %{id: ^id}}}

    assert [%{article_id: ^id, title: "Spark"}] = Ash.read!(SparkExamples.Workflow.Log)
  end

  test "composed and recursed Reactors can be declared after their callers" do
    fixture = Path.join([__DIR__, "fixtures", "reactor_composition.spark"])

    modules =
      [{fixture, File.read!(fixture)}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_reactor_composition.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    assert {:ok, %{payload: %{title: "Spark", state: :published}}} =
             Reactor.run(SparkExamples.Workflow.Parent, %{headline: "Spark"})

    assert {:ok, %{title: "Spark", state: :published}} =
             Reactor.run(SparkExamples.Workflow.Repeat, %{title: "Spark"})
  end

  test "circular Reactor composition reports its Spark source" do
    source = """
    spark 1
    reactor First { compose second, Second }
    reactor Second { compose first, First }
    """

    error =
      assert_raise CompileError, ~r/cannot order dependent Reactors: First, Second/, fn ->
        Ash.SparkFile.compile!([{"reactor_cycle.spark", source}])
      end

    assert error.file == "reactor_cycle.spark"
    assert error.line == 2
  end

  defmodule PubSub do
    def broadcast(topic, event, notification) do
      send(self(), {:broadcast, topic, event, notification})
      :ok
    end
  end
end
