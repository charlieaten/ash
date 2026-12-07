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

  defmodule NativeMappingTargets do
    use Spark.Dsl.Fragment, of: Ash.Resource

    actions do
      read :find do
        primary? true
        argument :search, :string, description: "The native lookup term."
      end
    end
  end

  defmodule NativeEvents do
    use Ash.Signals

    signals do
      signal :published do
        description "Published by a native resource."
        argument :tags, {:array, :string}, description: "The native signal's tags."
      end
    end
  end

  defmodule Badge do
    defstruct [:category, :name, :description, __spark_metadata__: nil]
  end

  defmodule Badges do
    @badge %Spark.Dsl.Entity{
      name: :badge,
      args: [{:optional, :category}, :name],
      target: Badge,
      describe: "Declares a badge for the resource.",
      schema: [category: [type: :atom], name: [type: :atom], description: [type: :string]]
    }

    @section %Spark.Dsl.Section{name: :badges, entities: [@badge]}
    use Spark.Dsl.Extension, sections: [@section]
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

  test "shows native schema documentation for named entities across declarations" do
    source = """
    spark 1
    resource HoverExample.NativeNames do
      domain HoverExample.Domain
      storage ets
      attributes do
        uuid_primary_key :id
      end
      aggregates do
        count :children_count, :children
      end
      signals_in do
        from HoverExample.Events do
          on :published, :record_publication
        end
      end
      code_interface do
        define :find_post, action: :read
      end
    end

    signals HoverExample.Events do
      signals do
        signal :published
      end
    end
    """

    for {text, label, signature, excerpt} <- [
          {"uuid_primary_key :id", ":id", "uuid_primary_key :id, :uuid", "primary key column"},
          {"count :children_count", ":children_count", "count :children_count",
           "named count aggregate"},
          {"signal :published", ":published", "signal :published", "Declares a signal"},
          {"on :published, :record_publication", ":record_publication", "on :record_publication",
           "Runs an action when a signal is emitted"},
          {"define :find_post", ":find_post", "define :find_post", "function"}
        ] do
      assert %{detail: ^signature, documentation: documentation} = hover(source, text, label, [])
      assert documentation =~ excerpt
    end

    assert %{
             detail: "signal HoverExample.Events, :published",
             documentation: "Phase `:after_action`"
           } =
             hover(source, "on :published, :record_publication", ":published", [])
  end

  test "signal references use the selected module’s declarations across files and fragments" do
    source = """
    spark 1
    resource HoverExample.Publisher do
      alias HoverExample.Events, as: Events
      storage embedded
      actions do
        create :publish do
          emit Events, :published
        end
      end
      signals_in do
        from Events do
          on :published, :record
          on :missing, :record_missing
        end
      end
    end
    """

    group = """
    spark 1
    signals HoverExample.Events do
      use_options fragments: [HoverExample.EventFields]
    end
    signals HoverExample.UnrelatedEvents do
      signals do
        signal :published, description: "This belongs to a different group."
      end
    end
    """

    fragment = """
    spark 1
    fragment HoverExample.EventFields for signals do
      signals do
        signal :published do
          phase :after_transaction
          description "Published to subscribers."
          argument :tags, {:array, :string}
        end
      end
    end
    """

    for context <- ["emit Events, :published", "on :published, :record"] do
      assert %{detail: "signal HoverExample.Events, :published", documentation: doc} =
               hover(source, context, ":published", [group, fragment])

      assert doc =~ "Published to subscribers."
      assert doc =~ "Phase `:after_transaction`"
      assert doc =~ "argument :tags, {:array, :string}"
      refute doc =~ "different group"
    end

    assert %{detail: "on signal: :missing", documentation: "The name of the signal."} =
             hover(source, "on :missing, :record_missing", ":missing", [group, fragment])
  end

  test "signal mapping hovers identify the field on the signal side" do
    project = """
    spark 1
    signals HoverExample.Events do
      use_options fragments: [HoverExample.FieldDeclarations]
    end
    fragment HoverExample.FieldDeclarations for signals do
      signals do
        signal :published do
          argument :tags, {:array, :string} do
            description "The tags included when the post is published."
          end
        end
      end
    end
    """

    source = """
    spark 1
    resource HoverExample.Post do
      alias HoverExample.Events, as: Events
      storage embedded
      actions do
        create :publish do
          emit Events, :published, fields: [tags: :saved_tags]
        end
        update :publish_changes do
          emit Events, :published do
            values [{:tags, arg(:sent_tags)}]
          end
        end
      end
      signals_in do
        from Events do
          on :published, :receive, inputs: [received: :tags], args: [{:search, :tags}]
          on :published, :replace do
            get_by [id: :signal_id, current: :inexistent]
          end
        end
      end
    end
    """

    for {context, label} <- [
          {"fields: [tags: :saved_tags]", "tags"},
          {"values [{:tags, arg(:sent_tags)}]", ":tags"},
          {"inputs: [received: :tags]", ":tags"},
          {"args: [{:search, :tags}]", ":tags"}
        ] do
      assert %{
               detail: "signal field :tags, {:array, :string}",
               documentation: "The tags included when the post is published."
             } = hover(source, context, label, [project])
    end

    assert %{detail: "signal field :signal_id, :uuid_v7", documentation: doc} =
             hover(source, "id: :signal_id", ":signal_id", [project])

    assert doc =~ "Generated when the signal is emitted."
    assert hover(source, "tags: :saved_tags", ":saved_tags", [project]) == nil
    assert hover(source, "received: :tags", "received", [project]) == nil
    assert hover(source, "current: :inexistent", ":inexistent", [project]) == nil
  end

  test "resource-side signal mapping hovers follow attributes and action arguments" do
    source = """
    spark 1
    signals HoverExample.Events do
      signals do
        signal :edited do
          argument :title, :string, description: "The signal title."
          argument :subject, :string
          argument :before, :string
          argument :after, :string
        end
      end
    end
    resource HoverExample.Post do
      storage embedded
      use_options fragments: [#{inspect(NativeMappingTargets)}, HoverExample.Handlers]
      attributes do
        attribute :title, :string, description: "The stored title."
      end
      actions do
        update :revise do
          accept [:title]
          argument :headline, :string, description: "The proposed headline."
          emit HoverExample.Events, :edited do
            fields [:title, subject: :title]
            values [before: previous(:title), after: arg(:headline)]
          end
        end
      end
    end
    fragment HoverExample.Handlers for resource do
      signals_in do
        from HoverExample.Events do
          on :edited, :revise, inputs: [headline: :after, title: :subject],
            args: [search: :before], get_by: [{:title, :subject}]
        end
      end
    end
    """

    for {context, label, type, description} <- [
          {"subject: :title", ":title", "attribute :title, :string", "The stored title."},
          {"previous(:title)", ":title", "attribute :title, :string", "The stored title."},
          {"arg(:headline)", ":headline", "argument :headline, :string",
           "The proposed headline."},
          {"inputs: [headline: :after", "headline", "argument :headline, :string",
           "The proposed headline."},
          {"title: :subject", "title", "attribute :title, :string", "The stored title."},
          {"search: :before", "search", "argument :search, Ash.Type.String",
           "The native lookup term."},
          {"get_by: [{:title, :subject}]", ":title", "attribute :title, :string",
           "The stored title."}
        ] do
      assert %{detail: ^type, documentation: ^description} = hover(source, context, label, [])
    end

    assert %{
             detail: "signal field :title, :string\nattribute :title, :string",
             documentation: "The signal title.\n\nThe stored title."
           } = hover(source, "fields [:title,", ":title", [])
  end

  test "generic action mapping hover describes the declared result fields" do
    source = """
    spark 1
    typed_struct HoverExample.Receipt do
      use_options fragments: [HoverExample.ResultFields]
    end
    fragment HoverExample.ResultFields for typed_struct do
      typed_struct do
        field :headline, :string, description: "The finalized headline."
      end
    end
    signals HoverExample.Events do
      signals do signal :published do argument :title, :string end end
    end
    resource HoverExample.Article do
      storage embedded
      attributes do attribute :headline, :integer end
      actions do
        action :publish, HoverExample.Receipt do
          emit HoverExample.Events, :published, fields: [title: :headline]
        end
        action :preview, :map do
          constraints fields: [title: [type: :string, description: "Preview text."]]
          emit HoverExample.Events, :published, fields: [:title]
        end
      end
    end
    """

    assert %{detail: "result field :headline, :string", documentation: "The finalized headline."} =
             hover(source, "title: :headline", ":headline", [])

    assert %{
             detail: "signal field :title, :string\nresult field :title, :string",
             documentation: "Preview text."
           } =
             hover(source, "fields: [:title]", ":title", [])
  end

  test "quoted signal mapping fields resolve escaped names and quoted keys" do
    source = ~S"""
    spark 1
    signals HoverExample.Events do
      signals do
        signal :published do
          argument :"display-title", :string, description: "The display title."
        end
      end
    end
    resource HoverExample.Post do
      storage embedded
      actions do
        create :publish do
          emit HoverExample.Events, :published, values: ["display-title": "New"]
        end
        update :republish do
          emit HoverExample.Events, :published, values: ['display-title': "Updated"]
        end
      end
      signals_in do
        from HoverExample.Events do
          on :published, :receive, inputs: [title: :"display\u002dtitle"]
        end
      end
    end
    """

    for {context, label} <- [
          {~S|"display-title": "New"|, ~S|"display-title"|},
          {~S|'display-title': "Updated"|, ~S|'display-title'|},
          {~S|title: :"display\u002dtitle"|, ~S|:"display\u002dtitle"|}
        ] do
      assert %{
               detail: ~S|signal field :"display-title", :string|,
               documentation: "The display title."
             } = hover(source, context, label, [])
    end
  end

  test "signal references show metadata from compiled native Ash modules" do
    source = """
    spark 1
    resource HoverExample.NativeEmitter do
      storage embedded
      actions do
        create :publish do
          emit #{inspect(NativeEvents)}, :published, values: [tags: ["ash"]]
        end
      end
    end
    """

    assert %{
             detail: "signal field :tags, {:array, Ash.Type.String}",
             documentation: "The native signal's tags."
           } = hover(source, ~s|values: [tags: ["ash"]]|, "tags", [])

    signature = "signal #{inspect(NativeEvents)}, :published"

    assert %{detail: ^signature, documentation: doc} =
             hover(source, ":published", ":published", [])

    assert doc =~ "Published by a native resource."
    assert doc =~ "Phase `:after_action`"
    assert doc =~ "argument :tags, {:array, Ash.Type.String}"
  end

  test "named extension entities hover when active and prefer authored descriptions" do
    source = """
    spark 1
    resource HoverExample.WithBadges do
      storage embedded
      badges do
        badge :featured
        badge :editorial, :staff_pick do
          description "Picked by the editorial team."
        end
      end
    end
    """

    assert hover(source, "badge :featured", ":featured", []) == nil
    options = [extensions: [resource: [Badges]]]

    assert %{detail: "badge :featured", documentation: "Declares a badge for the resource."} =
             hover(source, "badge :featured", ":featured", [], options)

    assert %{detail: "badge :staff_pick", documentation: "Picked by the editorial team."} =
             hover(source, "badge :editorial, :staff_pick", ":staff_pick", [], options)

    assert hover(source, "badge :editorial, :staff_pick", ":editorial", [], options) == nil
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

  defp hover(source, context, label, sources, options \\ []) do
    {start, _} = :binary.match(source, context)
    {offset, length} = :binary.match(context, label)
    Hover.item({source, start + offset + length}, label, fn -> sources end, options)
  end
end
