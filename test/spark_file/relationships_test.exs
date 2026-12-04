# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.RelationshipsTest do
  use ExUnit.Case, async: false

  setup_all do
    fixture = Path.join([__DIR__, "fixtures", "ordered_tags.spark"])

    modules =
      [{fixture, File.read!(fixture)}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_ordered_tags.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    :ok
  end

  test "dotted through paths follow the configured intermediate relationships" do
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

    assert %{sort: [%Ash.Query.Calculation{opts: opts}]} =
             Ash.Resource.Info.relationship(post_resource, :tags)

    assert %Ash.Query.Parent{
             expr: %Ash.Query.Ref{
               relationship_path: [:post_tags],
               attribute: :position
             }
           } = opts[:expr]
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

    loaded = Ash.load!(updated, [:post_tags, :managed_tags])
    assert Enum.sort(Enum.map(loaded.managed_tags, & &1.label)) == ["Apple", "Lime"]
    joins = loaded.post_tags
    assert Enum.sort(Enum.map(joins, & &1.tag_id)) == Enum.sort([apple_id, lime_id])
  end
end
