# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.HoverTest do
  use ExUnit.Case, async: true

  alias Ash.SparkFile.{Diagnostics, Hover}

  defmodule NativePipeline do
    use Spark.Dsl.Fragment, of: Ash.Resource

    pipelines do
      pipeline :prepare do
        description "A pipeline from a native fragment."
        change set_attribute(:title, "native")
      end
    end
  end

  @source """
  spark 1
  resource HoverExample.Post do
    @title_doc "Title shown in the feed."
    storage embedded
    resource do
      description "A post that appears in the feed."
    end
    attributes do
      attribute :title, :string, description: @title_doc
      attribute :labels, {:array, :string}
    end
    pipelines do
      pipeline :prepare, description: "The earlier declaration."
      pipeline :prepare do
        description "Normalize user input."
      end
    end
    actions do
      update :publish do
        description "Publish the draft."
        pipe_through [:prepare]
      end
    end
  end
  """

  test "shows descriptions for module and entity names" do
    assert %{
             detail: "resource HoverExample.Post",
             documentation: "A post that appears in the feed."
           } =
             hover("resource HoverExample.Post", "HoverExample.Post")

    assert %{detail: "attribute :title, :string", documentation: "Title shown in the feed."} =
             hover("attribute :title", ":title")

    assert %{detail: "attribute :labels, {:array, :string}"} =
             hover("attribute :labels", ":labels")

    assert %{detail: "update :publish", documentation: "Publish the draft."} =
             hover("update :publish", ":publish")
  end

  test "pipeline references use the description of the declaration Ash selects" do
    assert %{detail: "pipeline :prepare", documentation: "Normalize user input."} =
             hover("pipe_through [:prepare", ":prepare")

    assert %{documentation: "The earlier declaration."} =
             hover("pipeline :prepare,", ":prepare")
  end

  test "pipeline hover and duplicate warnings follow nested source and native fragment order" do
    source = """
    spark 1
    resource HoverExample.FragmentPost do
      storage embedded
      use_options fragments: [HoverExample.NativeOuter, HoverExample.Nested]
      attributes do
        attribute :title, :string
      end
      pipelines do
        pipeline :prepare do
          description "The local pipeline."
          change set_attribute(:title, "local")
        end
      end
      actions do
        update :publish do
          pipe_through :prepare
        end
      end
    end
    """

    outer = """
    spark 1
    fragment HoverExample.Outer for resource do
      use_options fragments: [HoverExample.Nested]
      pipelines do
        pipeline :prepare do
          description "The outer pipeline."
          change set_attribute(:title, "outer")
        end
      end
    end
    """

    nested = """
    spark 1
    fragment HoverExample.Nested for resource do
      pipelines do
        pipeline :prepare do
          description "The nested pipeline."
          change set_attribute(:title, "nested")
        end
      end
    end
    """

    native_outer =
      outer
      |> String.replace(
        "HoverExample.Outer for resource",
        "HoverExample.NativeOuter for resource"
      )
      |> String.replace(
        "[HoverExample.Nested]",
        "[HoverExample.Nested, #{inspect(NativePipeline)}]"
      )

    assert %{documentation: "A pipeline from a native fragment."} =
             hover(source, "pipe_through :prepare", ":prepare", [native_outer, nested])

    without_native =
      source
      |> String.replace("[HoverExample.NativeOuter, HoverExample.Nested]", "[HoverExample.Outer]")
      |> String.replace("HoverExample.FragmentPost", "HoverExample.SourceFragmentPost")

    assert %{documentation: "The nested pipeline."} =
             hover(without_native, "pipe_through :prepare", ":prepare", [outer, nested])

    sources = [
      {"native.spark", source},
      {"source.spark", without_native},
      {"outer.spark", outer},
      {"nested.spark", nested},
      {"native_outer.spark", native_outer}
    ]

    sources
    |> Ash.SparkFile.compile!()
    |> Code.compile_string()

    assert pipeline_value(HoverExample.FragmentPost) == "native"
    assert pipeline_value(HoverExample.SourceFragmentPost) == "nested"

    assert Enum.map(Ash.Resource.Info.pipelines(HoverExample.FragmentPost), & &1.description) ==
             [
               "The local pipeline.",
               "The outer pipeline.",
               "The nested pipeline.",
               "A pipeline from a native fragment."
             ]

    files = Map.new(sources)

    locations =
      for diagnostic <- Diagnostics.check(sources) do
        assert %{severity: :warning, file: file, line: line, column: first, end_column: last} =
                 diagnostic

        assert diagnostic.message =~ "Duplicate pipeline"
        text = Enum.at(String.split(Map.fetch!(files, file), "\n"), line - 1)
        {file, binary_part(text, first, last - first)}
      end

    assert Enum.sort(locations) ==
             Enum.sort([
               {"outer.spark", ":prepare"},
               {"nested.spark", ":prepare"},
               {"native_outer.spark", ":prepare"},
               {"native_outer.spark", inspect(NativePipeline)}
             ])
  end

  test "hover in a resource fragment shows the pipeline selected by each host" do
    fragment = """
    spark 1
    fragment HoverExample.SharedAction for resource do
      actions do
        create :publish do
          pipe_through :prepare
        end
      end
    end
    """

    first = """
    spark 1
    resource HoverExample.First do
      use_options fragments: [HoverExample.SharedAction]
      pipelines do
        pipeline :prepare, description: "Normalize input for the first resource."
      end
    end
    """

    second = """
    spark 1
    resource HoverExample.Second do
      use_options fragments: [HoverExample.SharedAction, #{inspect(NativePipeline)}]
      pipelines do
        pipeline :prepare, description: "Overridden by the native fragment."
      end
    end
    """

    assert %{
             detail: "pipeline :prepare",
             documentation: "Normalize input for the first resource."
           } =
             hover(fragment, "pipe_through :prepare", ":prepare", [first])

    assert %{documentation: documentation} =
             hover(fragment, "pipe_through :prepare", ":prepare", [first, second])

    assert documentation =~ "**HoverExample.First**\n\nNormalize input for the first resource."
    assert documentation =~ "**HoverExample.Second**\n\nA pipeline from a native fragment."
    refute documentation =~ "Overridden by the native fragment."
  end

  test "an unresolved later fragment hides a potentially overridden local description" do
    source =
      String.replace(
        @source,
        "storage embedded",
        "storage embedded\n  use_options fragments: [HoverExample.Unavailable]"
      )

    refute hover(source, "pipe_through [:prepare", ":prepare", [])
  end

  defp pipeline_value(resource) do
    assert %{changes: [%{change: {Ash.Resource.Change.SetAttribute, options}}]} =
             Ash.Resource.Info.action(resource, :publish)

    options[:value]
  end

  defp hover(context, label), do: hover(@source, context, label, [])

  defp hover(source, context, label, sources) do
    {start, _} = :binary.match(source, context)
    {offset, length} = :binary.match(context, label)
    Hover.item({source, start + offset + length}, label, fn -> sources end)
  end
end
