# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.HoverTest do
  use ExUnit.Case, async: true

  alias Ash.SparkFile.Hover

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

  test "pipeline hover follows nested source and native fragment order" do
    source = """
    spark 1
    resource HoverExample.FragmentPost do
      storage embedded
      use_options fragments: [HoverExample.Outer, #{inspect(NativePipeline)}]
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

    assert %{documentation: "A pipeline from a native fragment."} =
             hover(source, "pipe_through :prepare", ":prepare", [outer, nested])

    without_native =
      source
      |> String.replace(", #{inspect(NativePipeline)}", "")
      |> String.replace("HoverExample.FragmentPost", "HoverExample.SourceFragmentPost")

    assert %{documentation: "The nested pipeline."} =
             hover(without_native, "pipe_through :prepare", ":prepare", [outer, nested])

    fragments = [{"outer.spark", outer}, {"nested.spark", nested}]

    Ash.SparkFile.compile!([
      {"native.spark", source},
      {"source.spark", without_native} | fragments
    ])
    |> Code.compile_string()

    assert pipeline_value(HoverExample.FragmentPost) == "native"
    assert pipeline_value(HoverExample.SourceFragmentPost) == "nested"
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
