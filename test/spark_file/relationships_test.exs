# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.RelationshipsTest do
  use ExUnit.Case, async: false

  defmodule PriorityPostTags do
    use Ash.Resource.ManualRelationship

    require Ash.Query

    @impl true
    def load(posts, opts, context) do
      post_ids = Enum.map(posts, & &1.id)
      max_position = context.actor[:max_position] || Keyword.fetch!(opts, :max_position)

      query =
        Ash.Query.filter(
          context.query,
          post_id in ^post_ids and position <= ^max_position
        )

      with {:ok, tags} <-
             Ash.read(query,
               actor: context.actor,
               tenant: context.tenant,
               authorize?: context.authorize?
             ) do
        {:ok, Enum.group_by(tags, & &1.post_id)}
      end
    end

    def load_first_two(posts, context), do: load(posts, [max_position: 2], context)
  end

  setup_all do
    fixture = Path.join([__DIR__, "fixtures", "ordered_tags.spark"])

    modules =
      [{fixture, File.read!(fixture)}]
      |> Ash.SparkFile.compile!(
        bindings: %{
          "posts:first-two-tags" => &PriorityPostTags.load_first_two/2
        },
        behaviors: [
          manual_relationship: [
            priority_tags: [
              implementation: PriorityPostTags,
              arguments: [max_position: [type: :pos_integer, required: true]]
            ]
          ]
        ]
      )
      |> Code.compile_string("generated_ordered_tags.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    :ok
  end

  test "an aggregate runs the read action named in its Spark declaration" do
    source = """
    spark 1
    resource SparkExamples.AggregateRead.Child do
      domain SparkExamples.AggregateRead
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :published?, :boolean
      end
      relationships do belongs_to :parent, SparkExamples.AggregateRead.Parent end
      actions do
        defaults [read, create: [:published?, :parent_id]]
        read :public_only do
          filter expr(published? == true)
        end
      end
    end
    resource SparkExamples.AggregateRead.Parent do
      domain SparkExamples.AggregateRead
      storage ets
      attributes do uuid_primary_key :id end
      relationships do has_many :children, SparkExamples.AggregateRead.Child end
      actions do defaults [read, create: []] end
      aggregates do
        count :all_children, :children
        count :public_children, :children, read_action: :public_only
      end
    end
    """

    parent = SparkExamples.AggregateRead.Parent
    child = SparkExamples.AggregateRead.Child

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(parent)
      Ash.DataLayer.Ets.stop(child)

      for module <- [parent, child, SparkExamples.AggregateRead] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [] = Ash.SparkFile.Diagnostics.check([{"aggregate_read.spark", source}])
    record = Ash.create!(parent, %{})
    Ash.create!(child, %{parent_id: record.id, published?: true})
    Ash.create!(child, %{parent_id: record.id, published?: false})

    assert %{all_children: 2, public_children: 1} =
             Ash.load!(record, [:all_children, :public_children])
  end

  test "manage_relationship runs both native forms with action arguments" do
    source = """
    spark 1
    resource SparkExamples.ManagedRelationships.Venue do
      domain SparkExamples.ManagedRelationships
      storage ets
      attributes do
        uuid_primary_key :id
      end
      relationships do
        has_many :reactions, SparkExamples.ManagedRelationships.Reaction
      end
      actions do
        defaults [:read, create: []]
        update :set_reactions do
          require_atomic? false
          argument :reactions, {:array, :map}
          change manage_relationship(:reactions, type: :direct_control)
        end
        update :add_reaction do
          require_atomic? false
          argument :type, :atom
          change manage_relationship(:type, :reactions, value_is_key: :type, type: :create)
        end
      end
    end
    resource SparkExamples.ManagedRelationships.Reaction do
      domain SparkExamples.ManagedRelationships
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :type, :atom, allow_nil?: false, public?: true
      end
      relationships do
        belongs_to :venue, SparkExamples.ManagedRelationships.Venue
      end
      actions do
        defaults [:read, :destroy, create: [:type], update: [:type]]
      end
    end
    """

    modules =
      [{"managed_relationships.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string()

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    venue =
      SparkExamples.ManagedRelationships.Venue
      |> Ash.create!()
      |> Ash.Changeset.for_update(:set_reactions, %{reactions: [%{type: :like}]})
      |> Ash.update!()

    assert [%{type: :like}] = Ash.load!(venue, :reactions).reactions

    venue =
      venue
      |> Ash.Changeset.for_update(:add_reaction, %{type: :bookmark})
      |> Ash.update!()

    assert [:bookmark, :like] ==
             venue
             |> Ash.load!(:reactions)
             |> Map.get(:reactions)
             |> Enum.map(& &1.type)
             |> Enum.sort()
  end

  test "through lists follow the configured intermediate relationships" do
    post_resource = SparkExamples.OrderedTags.Post
    tag_resource = SparkExamples.OrderedTags.Tag
    join_resource = SparkExamples.OrderedTags.PostTag

    post = Ash.create!(post_resource)
    other_post = Ash.create!(post_resource)
    apple = Ash.create!(tag_resource, %{label: "Apple"})
    zebra = Ash.create!(tag_resource, %{label: "Zebra"})

    Ash.create!(join_resource, %{post_id: post.id, tag_id: apple.id, position: 2})
    Ash.create!(join_resource, %{post_id: post.id, tag_id: zebra.id, position: 1})
    Ash.create!(join_resource, %{post_id: other_post.id, tag_id: apple.id, position: 3})
    Ash.create!(join_resource, %{post_id: other_post.id, tag_id: zebra.id, position: 4})

    assert [
             %{first_tags: [%{label: "Zebra"}], top_tag: %{label: "Zebra"}, all_tags: first_all},
             %{first_tags: [%{label: "Apple"}], top_tag: %{label: "Apple"}, all_tags: second_all}
           ] = Ash.load!([post, other_post], [:first_tags, :top_tag, :all_tags])

    for tags <- [first_all, second_all] do
      assert Enum.sort(Enum.map(tags, & &1.label)) == ["Apple", "Zebra"]
    end

    assert [
             %{
               priority_count: 1,
               priority_exists: true,
               related_priority_count: 1,
               global_priority_count: 1,
               latest_position: 2,
               declared_latest_position: 2,
               ordered_priority_count: 1,
               twice_positions: 6,
               first_priority_label: "Zebra",
               declared_first_priority_label: "Zebra",
               declared_priority_count: 1,
               zebra_count: 1
             },
             %{
               priority_count: 0,
               priority_exists: false,
               related_priority_count: 0,
               global_priority_count: 1,
               latest_position: 4,
               declared_latest_position: 4,
               ordered_priority_count: 0,
               twice_positions: 14,
               first_priority_label: nil,
               declared_first_priority_label: nil,
               declared_priority_count: 0,
               zebra_count: 1
             }
           ] =
             Ash.load!([post, other_post], [
               :priority_count,
               :priority_exists,
               :related_priority_count,
               :global_priority_count,
               :latest_position,
               :declared_latest_position,
               :ordered_priority_count,
               :twice_positions,
               :first_priority_label,
               :declared_first_priority_label,
               :declared_priority_count,
               :zebra_count
             ])

    assert %{read_action: :ordered} =
             Ash.Resource.Info.aggregate(post_resource, :declared_latest_position)

    assert %{sort: [%Ash.Query.Calculation{opts: opts}, :label]} =
             Ash.Resource.Info.relationship(post_resource, :tags)

    assert %Ash.Query.Parent{
             expr: %Ash.Query.Ref{
               relationship_path: [:post_tags],
               attribute: :position
             }
           } = opts[:expr]
  end

  test "manual relationships call named host modules with options and named callbacks" do
    post_resource = SparkExamples.OrderedTags.Post
    tag_resource = SparkExamples.OrderedTags.Tag
    join_resource = SparkExamples.OrderedTags.PostTag

    [post, other_post, empty_post] = for _ <- 1..3, do: Ash.create!(post_resource)
    apple = Ash.create!(tag_resource, %{label: "Apple"})
    zebra = Ash.create!(tag_resource, %{label: "Zebra"})
    lime = Ash.create!(tag_resource, %{label: "Lime"})

    Ash.create!(join_resource, %{post_id: post.id, tag_id: apple.id, position: 2})
    Ash.create!(join_resource, %{post_id: post.id, tag_id: zebra.id, position: 1})
    Ash.create!(join_resource, %{post_id: post.id, tag_id: lime.id, position: 3})
    Ash.create!(join_resource, %{post_id: other_post.id, tag_id: apple.id, position: 1})

    apple_id = apple.id
    zebra_id = zebra.id

    assert [
             %{
               priority_post_tags: [%{tag_id: ^zebra_id}],
               first_two_post_tags: [%{tag_id: ^apple_id}, %{tag_id: ^zebra_id}],
               priority_tags: [%{label: "Zebra"}],
               manual_linked_rows: [%{tag_id: ^zebra_id}]
             },
             %{
               priority_post_tags: [%{tag_id: ^apple_id}],
               first_two_post_tags: [%{tag_id: ^apple_id}],
               priority_tags: [%{label: "Apple"}],
               manual_linked_rows: [%{tag_id: ^apple_id}]
             },
             %{
               priority_post_tags: [],
               first_two_post_tags: [],
               priority_tags: [],
               manual_linked_rows: []
             }
           ] =
             Ash.load!([post, other_post, empty_post], [
               :priority_post_tags,
               :first_two_post_tags,
               :priority_tags,
               :manual_linked_rows
             ])
  end

  test "manual through steps pass the read actor to the host callback" do
    post = Ash.create!(SparkExamples.OrderedTags.Post)
    tag = Ash.create!(SparkExamples.OrderedTags.Tag, %{label: "Private"})

    Ash.create!(SparkExamples.OrderedTags.PostTag, %{
      post_id: post.id,
      tag_id: tag.id,
      position: 1
    })

    assert %{priority_tags: [], manual_linked_rows: []} =
             Ash.load!(post, [:priority_tags, :manual_linked_rows], actor: %{max_position: 0})
  end

  test "identity lookup creates and removes join records through the declared update" do
    post_resource = SparkExamples.OrderedTags.Post
    tag_resource = SparkExamples.OrderedTags.Tag
    join_resource = SparkExamples.OrderedTags.PostTag
    post = Ash.create!(post_resource)
    apple = Ash.create!(tag_resource, %{label: "Apple"})
    zebra = Ash.create!(tag_resource, %{label: "Zebra"})

    Ash.create!(join_resource, %{post_id: post.id, tag_id: zebra.id, position: 1})

    assert {:error, %Ash.Error.Invalid{errors: errors}} =
             Ash.create(tag_resource, %{label: "Apple"})

    assert [
             %Ash.Error.Changes.InvalidChanges{
               fields: [:label],
               message: "tag label is already in use"
             }
           ] =
             errors

    updated =
      post
      |> Ash.Changeset.for_update(:replace_tags, %{labels: ["Apple", "Lime"]})
      |> Ash.update!()

    assert [
             %{id: apple_id, label: "Apple"},
             %{id: lime_id, label: "Lime"},
             %{id: zebra_id, label: "Zebra"}
           ] =
             tag_resource
             |> Ash.Query.sort(:label)
             |> Ash.read!()

    assert apple_id == apple.id
    assert zebra_id == zebra.id

    loaded = Ash.load!(updated, [:post_tags, :tags])
    assert Enum.sort(Enum.map(loaded.tags, & &1.label)) == ["Apple", "Lime"]
    joins = loaded.post_tags
    assert Enum.sort(Enum.map(joins, & &1.tag_id)) == Enum.sort([apple_id, lime_id])
  end
end
