# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.WorkflowTest do
  use ExUnit.Case, async: false

  test "wildcard actions, pipelines, signals, and a core notifier compose through Ash" do
    fixture = Path.join([__DIR__, "fixtures", "signal_publications.spark"])

    bindings = %{
      "article_origin" => &__MODULE__.article_origin/0,
      "article:preview" => &__MODULE__.preview/2
    }

    modules =
      [{fixture, File.read!(fixture)}]
      |> Ash.SparkFile.compile!(bindings: bindings)
      |> Code.compile_string("generated_workflow.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    assert "Preview: Spark" ==
             SparkExamples.Workflow.Article
             |> Ash.ActionInput.for_action(:preview, %{title: "Spark"})
             |> Ash.run_action!()

    result =
      SparkExamples.Workflow.Article
      |> Ash.Changeset.for_create(:publish, %{title: "Spark"})
      |> Ash.create!()

    assert %{state: :published, origin: "editor", id: id} = result
    topic = "posts:article:#{id}"
    assert_receive {:broadcast, ^topic, "publish", %{data: %{id: ^id}}}
    all_topic = "posts:all:#{id}"
    assert_receive {:broadcast, ^all_topic, "created", %{data: %{id: ^id}}}

    assert [%{article_id: ^id, title: "Spark"}] = Ash.read!(SparkExamples.Workflow.Log)
  end

  test "generic actions call Reactors defined in the same batch" do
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

    payload = %{title: "Spark", state: :published}

    assert {:ok, %{payload: ^payload, verified: ^payload}} =
             Reactor.run(SparkExamples.Workflow.Parent, %{headline: "Spark"})

    assert {:ok, %{title: "Spark", state: :published}} =
             Reactor.run(SparkExamples.Workflow.Repeat, %{title: "Spark"})

    publisher = SparkExamples.Workflow.Publisher

    preview = %{title: "Preview", state: :published}

    assert {:ok, %{payload: ^preview, verified: ^preview}} =
             apply(publisher, :publish_preview, ["Preview"])

    assert {:ok, %{title: "Preview", state: :published}} =
             apply(publisher, :repeat_preview, ["Preview"])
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

  def article_origin, do: "editor"
  def preview(input, _context), do: {:ok, "Preview: #{input.arguments.title}"}

  defmodule PubSub do
    def broadcast(topic, event, notification) do
      send(self(), {:broadcast, topic, event, notification})
      :ok
    end
  end
end
