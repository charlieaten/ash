# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.WorkflowTest do
  use ExUnit.Case, async: false

  import Ash.Signals.Test, only: [assert_emits_signal: 4]

  test "wildcard actions, pipelines, signals, and a core notifier compose through Ash" do
    fixture = Path.join([__DIR__, "fixtures", "signal_publications.spark"])

    bindings = %{
      "article_origin" => &__MODULE__.article_origin/0,
      "article:preview" => &__MODULE__.preview/2,
      "article:normalize-title" => &String.trim/1,
      "article:validate-title" => &__MODULE__.validate_title/2,
      "article:publish" => &__MODULE__.publish/2,
      "article:editorial" => &__MODULE__.editorial/2,
      "article:headline" => &__MODULE__.headline/1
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

    assert {:error, %Ash.Error.Invalid{errors: errors}} =
             SparkExamples.Workflow.Article
             |> Ash.Changeset.for_create(:publish, %{title: "?"})
             |> Ash.create()

    assert [%Ash.Error.Changes.InvalidAttribute{field: :title, message: "must contain a letter"}] =
             errors

    result =
      SparkExamples.Workflow.Article
      |> Ash.Changeset.for_create(:publish, %{title: " Spark "})
      |> Ash.create!()

    assert %{title: "Spark", state: :published, origin: "editor", id: id} = result
    topic = "posts:article:#{id}"
    assert_receive {:broadcast, ^topic, "publish", %{data: %{id: ^id}}}
    all_topic = "posts:all:#{id}"
    assert_receive {:broadcast, ^all_topic, "created", %{data: %{id: ^id}}}
    headline_topic = "posts:headline:#{id}"
    assert_receive {:broadcast, ^headline_topic, "headline", "Spark"}

    log_resource = SparkExamples.Workflow.Log
    assert [%{id: log_id, article_id: ^id, title: "Spark"}] = Ash.read!(log_resource)

    wrong_article =
      Ash.create!(log_resource, %{article_id: Ash.UUID.generate(), title: "Spark"},
        action: :record
      )

    wrong_title = Ash.create!(log_resource, %{article_id: id, title: "Other"}, action: :record)

    query = Ash.Query.for_read(SparkExamples.Workflow.Article, :editorial)
    assert query.limit == 1
    assert [%{id: ^id}] = Ash.read!(query)

    assert_emits_signal(
      SparkExamples.Workflow.Events,
      :renamed,
      %{new_title: "Revised", previous_title: "Spark", signal_id: rename_signal_id},
      fn -> Ash.update!(result, %{title: "Revised"}, action: :rename) end
    )

    assert %{title: "Revised", rename_signal_id: ^rename_signal_id} =
             Ash.get!(log_resource, log_id)

    assert %{title: "Spark", rename_signal_id: nil} = Ash.get!(log_resource, wrong_article.id)
    assert %{title: "Other", rename_signal_id: nil} = Ash.get!(log_resource, wrong_title.id)
  end

  test "generic actions call Reactors defined in the same batch" do
    fixture = Path.join([__DIR__, "fixtures", "reactor_composition.spark"])

    bindings = %{
      "counter:step" => SparkExamples.Workflow.Increment,
      "counter:increment" => &__MODULE__.increment/1,
      "counter:finished" => &__MODULE__.finished?/1
    }

    modules =
      [{fixture, File.read!(fixture)}]
      |> Ash.SparkFile.compile!(bindings: bindings)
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

    assert {:ok, %{count: 3}} =
             Reactor.run(SparkExamples.Workflow.CountToThree, %{count: 0})

    assert {:ok, %{count: 5}} =
             Reactor.run(SparkExamples.Workflow.CountToThree, %{count: 4})

    assert {:ok, %{count: 0}} =
             Reactor.run(SparkExamples.Workflow.CountToThree, %{count: -5})

    publisher = SparkExamples.Workflow.Publisher
    assert Ash.Resource.Info.primary_action!(publisher, :action).name == :repeat_preview

    preview = %{title: "Preview", state: :published}

    assert {:ok, %{payload: ^preview, verified: ^preview}} =
             apply(publisher, :publish_preview, ["Preview"])

    assert {:ok, %{title: "Preview", state: :published}} =
             apply(publisher, :repeat_preview, ["Preview"])
  end

  test "switch branches accept recursive sibling steps and run through Reactor" do
    source = """
    spark 1
    resource SparkExamples.Workflow.BranchPost do
      storage embedded
      actions do
        action :preview, :string do
          argument :title, :string, allow_nil?: false
          run implementation("preview")
        end
      end
    end

    reactor SparkExamples.Workflow.Branch do
      input :count
      switch :choose do
        on input(:count)
        matches? implementation("minimum_reached") do
          action :preview, SparkExamples.Workflow.BranchPost, :preview do
            inputs %{title: value("Branch")}
          end
          return :preview
        end
        default do
          collect :pending do
            argument :status, value(:pending)
          end
          return :pending
        end
      end
      return :choose
    end
    """

    sources = [{"branch.spark", source}]

    options = [
      bindings: %{
        "minimum_reached" => &__MODULE__.minimum_reached?/1,
        "preview" => &__MODULE__.preview/2
      }
    ]

    on_exit(fn ->
      for module <- [SparkExamples.Workflow.Branch, SparkExamples.Workflow.BranchPost] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    diagnostics = Ash.SparkFile.Diagnostics.check(sources, options)
    refute Enum.any?(diagnostics, &(&1.severity == :error))
    assert {:ok, "Preview: Branch"} = Reactor.run(SparkExamples.Workflow.Branch, %{count: 3})
    assert {:ok, %{status: :pending}} = Reactor.run(SparkExamples.Workflow.Branch, %{count: 2})
  end

  test "circular Reactor composition reports its Spark source" do
    source = """
    spark 1
    reactor First do compose :second, Second end
    reactor Second do compose :first, First end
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
  def increment(%{count: count}), do: {:ok, %{count: count + 1}}
  def finished?(%{count: count}), do: minimum_reached?(count)
  def minimum_reached?(count), do: count >= 3

  def validate_title(changeset, _context) do
    if String.match?(Ash.Changeset.get_attribute(changeset, :title) || "", ~r/\p{L}/u) do
      :ok
    else
      {:error, field: :title, message: "must contain a letter"}
    end
  end

  def headline(notification), do: notification.data.title

  def publish(changeset, _context),
    do: Ash.Changeset.change_attribute(changeset, :state, :published)

  def editorial(query, _context), do: Ash.Query.limit(query, 1)

  defmodule PubSub do
    def broadcast(topic, event, notification) do
      send(self(), {:broadcast, topic, event, notification})
      :ok
    end
  end
end
