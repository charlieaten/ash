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

  defmodule FilteredChildren do
    use Ash.Resource.ManualRelationship
    require Ash.Query

    @impl true
    def load(parents, options, context) do
      ids = Enum.map(parents, & &1.id)

      context.query
      |> Ash.Query.filter(parent_id in ^ids)
      |> Ash.Query.do_filter(Keyword.fetch!(options, :filter))
      |> Ash.read!()
      |> then(&{:ok, Enum.group_by(&1, fn child -> child.parent_id end)})
    end
  end

  defmodule FilteredRead do
    use Ash.Resource.ManualRead

    @impl true
    def read(query, _data_layer_query, options, _context) do
      query.resource
      |> Ash.Query.do_filter(Keyword.fetch!(options, :filter))
      |> Ash.read()
    end
  end

  test "manual action and relationship expressions use their compiled resource scopes" do
    source = """
    spark 1
    resource SparkExamples.ManualExpressions.Parent do
      domain SparkExamples.ManualExpressions
      storage ets
      ets do private? true end

      attributes do
        uuid_primary_key :id
        attribute :name, :string
      end

      relationships do
        has_many :visible_children, SparkExamples.ManualExpressions.Child do
          manual filtered_children(expr(visible? == true))
        end
      end

      actions do
        defaults [:read, create: [:name]]
        read :visible_parents, manual: filtered_read(expr(name == "Visible"))
      end
    end

    resource SparkExamples.ManualExpressions.Child do
      domain SparkExamples.ManualExpressions
      storage ets
      ets do private? true end

      attributes do
        uuid_primary_key :id
        attribute :parent_id, :uuid
        attribute :visible?, :boolean
      end

      actions do
        defaults [:read, create: [:parent_id, :visible?]]
      end
    end
    """

    behaviors = [
      manual_read: [
        filtered_read: [
          implementation: FilteredRead,
          arguments: [filter: [type: :any, required: true]]
        ]
      ],
      manual_relationship: [
        filtered_children: [
          implementation: FilteredChildren,
          arguments: [filter: [type: :any, required: true]]
        ]
      ]
    ]

    file = "manual_expressions.spark"
    parent_resource = SparkExamples.ManualExpressions.Parent
    child_resource = SparkExamples.ManualExpressions.Child

    on_exit(fn ->
      for module <- [parent_resource, child_resource, SparkExamples.ManualExpressions] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [] = Ash.SparkFile.Diagnostics.check([{file, source}], behaviors: behaviors)

    parent = Ash.create!(parent_resource, %{name: "Visible"})
    Ash.create!(parent_resource, %{name: "Hidden"})
    visible = Ash.create!(child_resource, %{parent_id: parent.id, visible?: true})
    Ash.create!(child_resource, %{parent_id: parent.id, visible?: false})

    assert [%{id: parent_id}] = Ash.read!(parent_resource, action: :visible_parents)
    assert parent_id == parent.id
    assert %{visible_children: [child]} = Ash.load!(parent, :visible_children)
    assert child.id == visible.id

    for {marker, included, excluded} <- [
          {"filtered_children(expr(", "visible?", "name"},
          {"filtered_read(expr(", "name", "visible?"}
        ] do
      [prefix, _] = String.split(source, marker, parts: 2)

      labels =
        Ash.SparkFile.Completion.items(
          prefix <> marker,
          [],
          %{},
          fn -> [source] end,
          source,
          fn -> %{} end,
          behaviors
        )
        |> Enum.map(& &1.label)

      assert included in labels
      refute excluded in labels
    end

    invalid =
      source
      |> String.replace("expr(visible? == true)", "expr(name == true)")
      |> String.replace(~s|expr(name == "Visible")|, ~s|expr(visible? == "Visible")|)

    errors = Ash.SparkFile.Diagnostics.check([{file, invalid}], behaviors: behaviors)

    assert Enum.map(errors, fn error ->
             text = invalid |> String.split("\n") |> Enum.at(error.line - 1)
             {error.severity, binary_part(text, error.column, error.end_column - error.column)}
           end) == [{:error, "name"}, {:error, "visible?"}]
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

  test "cascades use the named destination actions and scope editor feedback to the relationship" do
    source = """
    spark 1
    resource SparkExamples.Cascades.Parent do
      domain SparkExamples.Cascades
      storage ets
      ets do private? true end

      attributes do
        uuid_primary_key :id
        attribute :name, :string
      end

      relationships do
        has_many :children, SparkExamples.Cascades.Child
        has_one :featured, SparkExamples.Cascades.Child
      end

      actions do
        defaults [:read, create: [:name]]

        update :rename do
          require_atomic? false
          accept [:name]
          change cascade_update(:children, action: :rename_child, read_action: :editable, copy_inputs: [:name])
        end

        destroy :purge do
          require_atomic? false
          change cascade_destroy(:children, [action: :remove_child, read_action: :editable])
        end
      end
    end

    resource SparkExamples.Cascades.Child do
      domain SparkExamples.Cascades
      storage ets
      ets do private? true end

      attributes do
        uuid_primary_key :id
        attribute :name, :string
      end

      relationships do
        belongs_to :parent, SparkExamples.Cascades.Parent
      end

      actions do
        defaults [:read, create: [:name, :parent_id]]

        read :editable do
          filter expr(name != "Keep")
        end

        update :rename_child do
          require_atomic? false
          accept [:name]
        end

        destroy :remove_child
      end
    end
    """

    parent = SparkExamples.Cascades.Parent
    child = SparkExamples.Cascades.Child

    on_exit(fn ->
      for module <- [parent, child, SparkExamples.Cascades] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [] = Ash.SparkFile.Diagnostics.check([{"cascade.spark", source}])
    record = Ash.create!(parent, %{name: "Original"})
    edit = Ash.create!(child, %{name: "Change", parent_id: record.id})
    keep = Ash.create!(child, %{name: "Keep", parent_id: record.id})

    assert %{name: "New"} = record = Ash.update!(record, %{name: "New"}, action: :rename)
    assert %{name: "New"} = Ash.get!(child, edit.id)
    assert %{name: "Keep"} = Ash.get!(child, keep.id)

    assert :ok = Ash.destroy!(record, action: :purge)

    assert [%{id: keep.id, name: "Keep"}] ==
             Enum.map(Ash.read!(child), &Map.take(&1, [:id, :name]))

    invalid =
      source
      |> String.replace(
        "action: :rename_child, read_action: :editable",
        "action: :remove_child, read_action: :edtiable"
      )
      |> String.replace("change cascade_destroy(:children", "change cascade_destroy(:chidren")
      |> String.replace(
        "accept [:name]\n      change cascade_update",
        "accept [:name]\n      change relate_actor(:children)\n      change cascade_update"
      )

    diagnostics =
      [{"cascade.spark", invalid}]
      |> Ash.SparkFile.Diagnostics.check()
      |> Enum.sort_by(&{&1.line, &1.column})

    assert Enum.map(diagnostics, fn item ->
             assert item.severity == :error
             line = Enum.at(String.split(invalid, "\n"), item.line - 1)
             binary_part(line, item.column, item.end_column - item.column)
           end) == [":children", ":remove_child", ":edtiable", ":chidren"]

    assert Enum.any?(diagnostics, &(&1.message =~ "no update action :remove_child"))
    assert Enum.any?(diagnostics, &(&1.message =~ "no read action :edtiable"))

    wrong_destroy = String.replace(source, "action: :remove_child", "action: :rename_child")

    assert [%{message: message} = diagnostic] =
             Ash.SparkFile.Diagnostics.check([{"cascade.spark", wrong_destroy}])

    text = Enum.at(String.split(wrong_destroy, "\n"), diagnostic.line - 1)

    assert binary_part(text, diagnostic.column, diagnostic.end_column - diagnostic.column) ==
             ":rename_child"

    assert message =~ "no destroy action :rename_child"

    no_primary =
      source
      |> String.replace("action: :rename_child, ", "")
      |> String.replace(
        "update :rename_child do\n      require_atomic? false\n      accept [:name]\n    end",
        ""
      )

    assert [%{message: message}] =
             Ash.SparkFile.Diagnostics.check([{"cascade.spark", no_primary}])

    assert message =~ "has no primary update action"

    complete = fn marker, suffix ->
      [prefix, _rest] = String.split(source, marker, parts: 2)

      Ash.SparkFile.Completion.items(
        prefix <> marker <> suffix,
        [],
        %{},
        fn -> [source] end,
        source
      )
      |> Enum.map(& &1.label)
    end

    assert complete.("cascade_update(:children, action: ", ":") == [":rename_child"]
    assert complete.("cascade_destroy(:children, [action: ", ":") == [":remove_child"]
    assert complete.("action: :rename_child, read_action: ", ":") == [":editable", ":read"]
    assert complete.("accept [:name]\n      ", "change relate_actor(") == [":featured"]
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

  test "aggregates resolve an explicit or inherited non-primary read action" do
    source = """
    spark 1
    alias SparkExamples.AggregateActionChoice.Child, as: Child
    resource SparkExamples.AggregateActionChoice.Parent do
      domain SparkExamples.AggregateActionChoice
      storage ets
      ets do private? true end
      attributes do uuid_primary_key :id end
      actions do
        defaults [:read, :create]
        read :find_selected do
          filter expr(chosen_related > 0)
        end
        read :find_missing do
          filter expr(count(Child) > 0)
        end
        read :find_wrong do
          filter expr(count(Child, read_action: :create) > 0)
        end
        read :find_missing_hop do
          filter expr(count(rated_children.parent.children.parent) > 0)
        end
      end
      relationships do
        has_many :children, Child, destination_attribute: :parent_id
        has_many :rated_children, Child do
          destination_attribute :parent_id
          read_action :rated
          read_action_arguments %{minimum: 3}
        end
      end
      aggregates do
        count :missing_related, [:children]
        count :missing_unrelated, Child
        count :chosen_related, :children, read_action: :selected
        count :chosen_unrelated, Child, read_action: :selected
        count :inherited, :rated_children
        count :nested, [:rated_children, :parent]
        count :missing_hop, [:rated_children, :parent, :children, :parent], read_action: :read
      end
    end

    resource SparkExamples.AggregateActionChoice.Child do
      domain SparkExamples.AggregateActionChoice
      storage ets
      ets do private? true end
      attributes do
        uuid_primary_key :id
        attribute :parent_id, :uuid
        attribute :rating, :integer
      end
      relationships do
        belongs_to :parent, SparkExamples.AggregateActionChoice.Parent, define_attribute?: false
      end
      actions do
        defaults [create: [:parent_id, :rating]]
        read :selected do
          filter expr(rating >= 2)
        end
        read :rated do
          argument :minimum, :integer, allow_nil?: false
          filter expr(rating >= ^arg(:minimum))
        end
      end
    end
    """

    parent = SparkExamples.AggregateActionChoice.Parent
    child = SparkExamples.AggregateActionChoice.Child

    on_exit(fn ->
      for module <- [parent, child, SparkExamples.AggregateActionChoice] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    file = "aggregate_action_choice.spark"

    {diagnostics, _output} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Ash.SparkFile.Diagnostics.check([{file, source}])
      end)

    assert Enum.map(Enum.sort_by(diagnostics, & &1.line), fn diagnostic ->
             issue =
               if diagnostic.message =~ "without a primary read action",
                 do: :missing,
                 else: :wrong

             if issue == :wrong,
               do: assert(diagnostic.message =~ "No such action :create of type :read")

             line = Enum.at(String.split(source, "\n"), diagnostic.line - 1)

             token =
               binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)

             {issue, diagnostic.severity, token}
           end) == [
             {:missing, :error, "Child"},
             {:wrong, :error, ":create"},
             {:missing, :error, "children"},
             {:missing, :warning, ":children"},
             {:missing, :warning, "Child"},
             {:missing, :warning, ":children"}
           ]

    for name <- [:missing_related, :missing_unrelated] do
      assert %Ash.Query{valid?: false, errors: [%Ash.Error.Query.NoReadAction{resource: ^child}]} =
               Ash.Query.load(parent, name)
    end

    assert %Ash.Query{
             valid?: false,
             errors: [
               %Ash.Error.Query.NoReadAction{
                 resource: ^child,
                 relationship_path: [:rated_children, :parent, :children]
               }
             ]
           } = Ash.Query.load(parent, :missing_hop)

    assert {:error, %Ash.Error.Query.NoReadAction{resource: ^child}} =
             Ash.Query.Aggregate.new(parent, :without_read, :count, resource: child)

    assert {:error, %Ash.Error.Invalid.NoSuchAction{resource: ^child, action: :create}} =
             Ash.Query.Aggregate.new(parent, :wrong_action, :count,
               resource: child,
               read_action: :create
             )

    target_query = Ash.Query.for_read(child, :selected)

    assert {:ok, %Ash.Query.Aggregate{read_action: :selected}} =
             Ash.Query.Aggregate.new(parent, :prepared, :count,
               resource: child,
               query: target_query
             )

    record = Ash.create!(parent, %{})
    for rating <- [1, 2, 3], do: Ash.create!(child, %{parent_id: record.id, rating: rating})
    Ash.create!(child, %{rating: 4})

    assert %{chosen_related: 2, chosen_unrelated: 3, inherited: 1} =
             Ash.load!(record, [:chosen_related, :chosen_unrelated, :inherited])

    assert %{nested: 1} = Ash.load!(record, :nested, authorize?: true)

    assert [%{id: id}] = Ash.read!(parent, action: :find_selected)
    assert id == record.id

    assert [%{aggregates: %{selected: 3}}] =
             parent
             |> Ash.Query.aggregate(:selected, :count, child, read_action: :selected)
             |> Ash.read!()

    repaired =
      String.replace(
        source,
        "has_many :children, Child, destination_attribute: :parent_id",
        "has_many :children, Child, destination_attribute: :parent_id, read_action: :selected"
      )

    {diagnostics, _output} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Ash.SparkFile.Diagnostics.check([{file, repaired}])
      end)

    refute Enum.any?(diagnostics, &String.contains?(&1.message, "Aggregate :missing_hop"))

    refute Enum.any?(diagnostics, fn diagnostic ->
             diagnostic.severity == :error and
               diagnostic.message =~ "without a primary read action" and
               Enum.at(String.split(repaired, "\n"), diagnostic.line - 1) =~ "rated_children"
           end)

    assert %{missing_hop: 2} = Ash.load!(record, :missing_hop, authorize?: true)

    needs_arguments =
      String.replace(
        repaired,
        ":parent_id, read_action: :selected",
        ":parent_id, read_action: :rated"
      )

    {diagnostics, _output} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Ash.SparkFile.Diagnostics.check([{file, needs_arguments}])
      end)

    assert Enum.any?(diagnostics, fn diagnostic ->
             line = Enum.at(String.split(needs_arguments, "\n"), diagnostic.line - 1)

             token =
               binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)

             diagnostic.severity == :error and token == "children" and
               diagnostic.message =~
                 "Read action :rated on #{inspect(child)} requires arguments [:minimum]"
           end)

    assert %Ash.Query{
             valid?: false,
             errors: [
               %Ash.Error.Query.MissingAggregateReadArguments{
                 resource: ^child,
                 arguments: [:minimum],
                 relationship_path: [:rated_children, :parent, :children]
               }
             ]
           } = Ash.Query.load(parent, :missing_hop)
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
          change manage_relationship(:type, :reactions, value_is_key: :type, on_no_match: {:create, :add})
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
        create :add do
          accept [:type]
        end
      end
    end
    """

    assert [] = Ash.SparkFile.Diagnostics.check([{"managed_relationships.spark", source}])

    invalid =
      String.replace(source, "on_no_match: {:create, :add}", "on_no_match: {:create, :read}")

    assert [%{message: message, line: line, column: start, end_column: finish}] =
             Ash.SparkFile.Diagnostics.check([{"managed_relationships.spark", invalid}])

    assert message =~ "no create action :read on SparkExamples.ManagedRelationships.Reaction"

    assert invalid
           |> String.split("\n")
           |> Enum.at(line - 1)
           |> binary_part(start, finish - start) ==
             ":read"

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

  test "many-to-many aggregates use the read action configured on the join relationship" do
    source = """
    spark 1
    resource SparkExamples.AggregateJoin.Post do
      domain SparkExamples.AggregateJoin
      storage ets
      ets do private? true end
      attributes do uuid_primary_key :id end
      actions do
        defaults [:read, :create]
        read :with_tags do
          filter expr(count(tags) > 0)
        end
      end
      relationships do
        has_many :tag_links, SparkExamples.AggregateJoin.TagLink do
          destination_attribute :post_id
          read_action :visible
          read_action_arguments %{visible?: true}
        end
        many_to_many :tags, SparkExamples.AggregateJoin.Tag do
          through SparkExamples.AggregateJoin.TagLink
          join_relationship :tag_links
          source_attribute_on_join_resource :post_id
          destination_attribute_on_join_resource :tag_id
        end
      end
      aggregates do
        count :tag_count, :tags, read_action: :read
      end
    end

    resource SparkExamples.AggregateJoin.TagLink do
      domain SparkExamples.AggregateJoin
      storage ets
      ets do private? true end
      attributes do
        uuid_primary_key :id
        attribute :post_id, :uuid
        attribute :tag_id, :uuid
        attribute :visible?, :boolean
      end
      actions do
        defaults [create: [:post_id, :tag_id, :visible?]]
        read :visible do
          argument :visible?, :boolean, allow_nil?: false
          filter expr(visible? == ^arg(:visible?))
        end
      end
    end

    resource SparkExamples.AggregateJoin.Tag do
      domain SparkExamples.AggregateJoin
      storage ets
      ets do private? true end
      attributes do uuid_primary_key :id end
      actions do
        defaults [:read, :create]
        read :limited do
          argument :minimum, :integer, allow_nil?: false
        end
      end
    end
    """

    post = SparkExamples.AggregateJoin.Post
    tag_link = SparkExamples.AggregateJoin.TagLink
    tag = SparkExamples.AggregateJoin.Tag

    on_exit(fn ->
      for module <- [post, tag_link, tag, SparkExamples.AggregateJoin] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    file = "aggregate_join.spark"

    broken =
      source
      |> String.replace("      read_action :visible\n", "")
      |> String.replace("      read_action_arguments %{visible?: true}\n", "")

    {diagnostics, _output} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Ash.SparkFile.Diagnostics.check([{file, broken}])
      end)

    assert Enum.map(Enum.sort_by(diagnostics, & &1.line), fn diagnostic ->
             assert diagnostic.message =~ inspect(tag_link)
             assert diagnostic.message =~ "without a primary read action"
             line = Enum.at(String.split(broken, "\n"), diagnostic.line - 1)

             token =
               binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)

             {diagnostic.severity, token}
           end) == [{:error, "tags"}, {:warning, ":tags"}]

    missing_argument =
      String.replace(source, "      read_action_arguments %{visible?: true}\n", "")

    {diagnostics, _output} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Ash.SparkFile.Diagnostics.check([{file, missing_argument}])
      end)

    assert Enum.map(Enum.sort_by(diagnostics, & &1.line), fn diagnostic ->
             assert diagnostic.message =~
                      "Read action :visible on #{inspect(tag_link)} requires arguments [:visible?]"

             line = Enum.at(String.split(missing_argument, "\n"), diagnostic.line - 1)

             token =
               binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)

             {diagnostic.severity, token}
           end) == [{:error, "tags"}, {:warning, ":tags"}]

    assert %Ash.Query{
             valid?: false,
             errors: [
               %Ash.Error.Query.MissingAggregateReadArguments{
                 resource: ^tag_link,
                 action: :visible,
                 arguments: [:visible?],
                 relationship_path: [:tags]
               }
             ]
           } = Ash.Query.load(post, :tag_count)

    {diagnostics, _output} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Ash.SparkFile.Diagnostics.check([{file, source}])
      end)

    assert diagnostics == []

    with_tag = Ash.create!(post, %{})
    _without_visible_tags = Ash.create!(post, %{})

    for visible? <- [true, false] do
      tag = Ash.create!(tag, %{})
      Ash.create!(tag_link, %{post_id: with_tag.id, tag_id: tag.id, visible?: visible?})
    end

    assert %{tag_count: 1, tags: [_tag]} = Ash.load!(with_tag, [:tag_count, :tags])
    assert [%{id: id}] = Ash.read!(Ash.Query.for_read(post, :with_tags))
    assert id == with_tag.id

    require Ash.Expr
    prepared = Ash.Query.for_read(tag, :limited, %{minimum: 1})
    filtered = Ash.Query.do_filter(post, Ash.Expr.expr(count(tags, query: ^prepared) > 0))
    assert [%{id: ^id}] = Ash.read!(filtered)

    missing_terminal =
      String.replace(source, "      filter expr(count(tags) > 0)\n", """
            filter expr(count(tags, read_action: :limited) > 0)
          end
          read :with_unrelated do
            filter expr(count(SparkExamples.AggregateJoin.Tag, read_action: :limited) > 0)
      """)

    {diagnostics, _output} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Ash.SparkFile.Diagnostics.check([{file, missing_terminal}])
      end)

    assert Enum.map(Enum.sort_by(diagnostics, & &1.line), fn diagnostic ->
             assert diagnostic.message =~
                      "Read action :limited on #{inspect(tag)} requires arguments [:minimum]"

             line = Enum.at(String.split(missing_terminal, "\n"), diagnostic.line - 1)

             token =
               binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)

             {diagnostic.severity, token}
           end) == [{:error, ":limited"}, {:error, ":limited"}]
  end

  test "Mnesia many-to-many reads resolve both join and destination filters for each parent" do
    source = """
    spark 1
    resource SparkExamples.AggregateJoinParent.Post do
      domain SparkExamples.AggregateJoinParent
      storage mnesia
      attributes do
        uuid_primary_key :id
        attribute :bucket, :integer, default: 1
        attribute :minimum, :integer
        attribute :join_allowed?, :boolean
      end
      actions do
        defaults [:read, create: [:minimum, :join_allowed?]]
        read :matching do
          filter expr(count(tags, filter: expr(score >= parent(minimum))) == 2)
        end
        read :with_join do
          filter expr(count(tags) == 3)
        end
      end
      relationships do
        has_many :tag_links, SparkExamples.AggregateJoinParent.TagLink do
          source_attribute :bucket
          destination_attribute :bucket
          read_action :ranked
          read_action_arguments %{minimum: 1}
          filter expr(parent(join_allowed?))
        end
        many_to_many :tags, SparkExamples.AggregateJoinParent.Tag do
          through SparkExamples.AggregateJoinParent.TagLink
          join_relationship :tag_links
          source_attribute :bucket
          source_attribute_on_join_resource :bucket
          destination_attribute_on_join_resource :tag_id
        end
      end
    end

    resource SparkExamples.AggregateJoinParent.TagLink do
      domain SparkExamples.AggregateJoinParent
      storage mnesia
      attributes do
        uuid_primary_key :id
        attribute :bucket, :integer, default: 1
        attribute :tag_id, :uuid
        attribute :rank, :integer
      end
      actions do
        defaults [create: [:tag_id, :rank]]
        read :ranked do
          argument :minimum, :integer, allow_nil?: false
          filter expr(rank >= arg(:minimum))
        end
      end
    end

    resource SparkExamples.AggregateJoinParent.Tag do
      domain SparkExamples.AggregateJoinParent
      storage mnesia
      attributes do
        uuid_primary_key :id
        attribute :score, :integer
        attribute :visible?, :boolean, default: true
      end
      actions do defaults [:read, create: [:score, :visible?]] end
      policies do
        policy action(:create) do
          authorize_if always()
        end
        policy action(:read) do
          authorize_if expr(visible?)
        end
      end
    end
    """

    domain = SparkExamples.AggregateJoinParent
    post = SparkExamples.AggregateJoinParent.Post
    tag_link = SparkExamples.AggregateJoinParent.TagLink
    tag = SparkExamples.AggregateJoinParent.Tag
    assert [] = Ash.SparkFile.Diagnostics.check([{"aggregate_join_parent.spark", source}])

    Ash.DataLayer.Mnesia.start(domain)

    on_exit(fn ->
      for resource <- [post, tag_link, tag] do
        :mnesia.delete_table(Ash.DataLayer.Mnesia.Info.table(resource))
      end

      for module <- [post, tag_link, tag, domain] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    low = Ash.create!(post, %{minimum: 0, join_allowed?: true})
    high = Ash.create!(post, %{minimum: 15, join_allowed?: true})
    blocked = Ash.create!(post, %{minimum: 0, join_allowed?: false})

    for {score, rank} <- [{10, 1}, {20, 1}, {30, 1}, {40, 0}] do
      destination = Ash.create!(tag, %{score: score})
      Ash.create!(tag_link, %{tag_id: destination.id, rank: rank})
    end

    high_id = high.id
    assert [%{id: ^high_id}] = Ash.read!(post, action: :matching)

    assert Enum.sort(Enum.map(Ash.read!(post, action: :with_join), & &1.id)) ==
             Enum.sort([low.id, high_id])

    import Ash.Expr, only: [expr: 1]
    native_filter = expr(count(tags, filter: expr(score >= parent(minimum))) == 2)
    assert [%{id: ^high_id}] = Ash.read!(Ash.Query.do_filter(post, native_filter))

    hidden = Ash.create!(tag, %{score: 0, visible?: false})
    Ash.create!(tag_link, %{tag_id: hidden.id, rank: 1})

    parent_filtered =
      tag
      |> Ash.Query.do_filter(expr(score >= parent(minimum)), parent_stack: [post])
      |> Ash.Query.sort(:score)
      |> Ash.Query.offset(1)
      |> Ash.Query.limit(1)

    assert [%{tags: [%{score: 20}]}, %{tags: [%{score: 30}]}, %{tags: []}] =
             Ash.load!([low, high, blocked], [tags: parent_filtered], authorize?: true)
  end

  for data_layer <- ["ets", "mnesia"] do
    test "inline aggregate filters compose with the declared query on #{data_layer}" do
      data_layer = unquote(data_layer)
      domain = Module.concat(SparkExamples, "AggregateFilter" <> Macro.camelize(data_layer))

      source = """
      spark 1
      resource #{inspect(domain)}.Group do
        domain #{inspect(domain)}
        storage #{data_layer}
        #{if data_layer == "ets", do: "ets do private? true end", else: ""}
        attributes do
          uuid_primary_key :id
          attribute :threshold, :integer
          attribute :bucket, :integer, default: 1
        end
        actions do
          defaults [:read, create: [:threshold]]
          read :matching do
            filter expr(count(entries,
              query: [filter: expr(score >= parent(threshold))],
              filter: expr(eligible?)) == 1)
          end
          read :best_score do
            filter expr(first(entries, field: :score, query: [sort: [score: :desc]],
              filter: expr(eligible?)) == 20)
          end
        end
        relationships do
          has_many :entries, #{inspect(domain)}.Entry, destination_attribute: :group_id
          has_many :shared_entries, #{inspect(domain)}.Entry, source_attribute: :bucket, destination_attribute: :bucket
          has_many :all_entries, #{inspect(domain)}.Entry, no_attributes?: true
        end
      end

      resource #{inspect(domain)}.Entry do
        domain #{inspect(domain)}
        storage #{data_layer}
        #{if data_layer == "ets", do: "ets do private? true end", else: ""}
        attributes do
          uuid_primary_key :id
          attribute :group_id, :uuid
          attribute :score, :integer
          attribute :bucket, :integer, default: 1
          attribute :eligible?, :boolean
        end
        actions do defaults [:read, create: [:group_id, :score, :eligible?]] end
        policies do
          policy action(:create) do
            authorize_if always()
          end
          policy action(:read) do
            authorize_if expr(score < 30)
          end
        end
      end
      """

      group = Module.concat(domain, Group)
      entry = Module.concat(domain, Entry)

      on_exit(fn ->
        if data_layer == "mnesia" do
          for resource <- [group, entry],
              do: :mnesia.delete_table(Ash.DataLayer.Mnesia.Info.table(resource))
        end

        for module <- [group, entry, domain] do
          :code.purge(module)
          :code.delete(module)
        end
      end)

      assert [] = Ash.SparkFile.Diagnostics.check([{"aggregate_filters.spark", source}])
      if data_layer == "mnesia", do: Ash.DataLayer.Mnesia.start(domain)

      matching = Ash.create!(group, %{threshold: 10})
      other = Ash.create!(group, %{threshold: 30})

      for {record, score, eligible?} <- [
            {matching, 20, true},
            {matching, 3, true},
            {matching, 30, false},
            {other, 5, true}
          ] do
        Ash.create!(entry, %{group_id: record.id, score: score, eligible?: eligible?})
      end

      id = matching.id
      assert [%{id: ^id}] = Ash.read!(group, action: :matching)
      assert [%{id: ^id}] = Ash.read!(group, action: :best_score)

      import Ash.Expr, only: [expr: 1]

      native_filter =
        expr(count(entries, query: [filter: expr(score >= parent(threshold) and eligible?)]) == 1)

      assert [%{id: ^id}] = Ash.read!(Ash.Query.do_filter(group, native_filter))

      prepared = Ash.Query.for_read(entry, :read) |> Ash.Query.do_filter(score: [gte: 10])

      prepared_filter =
        expr(count(entries, query: ^prepared, filter: expr(eligible?)) == 1)

      assert [%{id: ^id}] = Ash.read!(Ash.Query.do_filter(group, prepared_filter))

      parent_filtered =
        entry
        |> Ash.Query.do_filter(expr(score >= parent(threshold)), parent_stack: [group])
        |> Ash.Query.sort(:score)
        |> Ash.Query.limit(1)

      assert [%{shared_entries: [%{score: 20}]}, %{shared_entries: [%{score: 30}]}] =
               Ash.load!([matching, other], [shared_entries: parent_filtered], authorize?: false)

      assert [%{all_entries: [%{score: 20}]}, %{all_entries: [%{score: 30}]}] =
               Ash.load!([matching, other], [all_entries: parent_filtered], authorize?: false)

      assert [%{shared_entries: [%{score: 20}]}, %{shared_entries: []}] =
               Ash.load!([matching, other], [shared_entries: parent_filtered], authorize?: true)
    end
  end

  test "empty-path aggregates authorize the selected action on the current record" do
    source = """
    spark 1
    resource SparkExamples.SelfAggregate.Entry do
      domain SparkExamples.SelfAggregate
      storage ets
      ets do private? true end

      attributes do
        uuid_primary_key :id
        attribute :visible?, :boolean, public?: true
      end

      actions do
        defaults [:read, create: [:visible?]]
        read :visible
        read :matching do
          filter expr(count([], read_action: :visible) > 0)
        end
      end

      aggregates do
        count :visible_count, [], read_action: :visible
      end

      policies do
        policy action([:read, :create, :matching]) do
          authorize_if always()
        end
        policy action(:visible) do
          authorize_if expr(visible?)
        end
      end
    end
    """

    entry = SparkExamples.SelfAggregate.Entry

    on_exit(fn ->
      for module <- [entry, SparkExamples.SelfAggregate] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [] = Ash.SparkFile.Diagnostics.check([{"self_aggregate.spark", source}])

    visible = Ash.create!(entry, %{visible?: true})
    hidden = Ash.create!(entry, %{visible?: false})

    assert [%{id: id}] = Ash.read!(entry, action: :matching, authorize?: true)
    assert id == visible.id

    require Ash.Expr
    native_filter = Ash.Expr.expr(count([], read_action: :visible) > 0)
    assert [%{id: ^id}] = Ash.read!(Ash.Query.do_filter(entry, native_filter), authorize?: true)

    assert %{visible_count: 1} = Ash.load!(visible, :visible_count, authorize?: true)
    assert %{visible_count: 0} = Ash.load!(hidden, :visible_count, authorize?: true)

    assert Ash.read!(entry, action: :matching, authorize?: false)
           |> Enum.map(& &1.id)
           |> Enum.sort() == Enum.sort([visible.id, hidden.id])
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

    assert %{late_post_tags: [%{position: 2}]} = Ash.load!(post, :late_post_tags)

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

  test "Mnesia through paths retain parent membership and apply each hop's read action" do
    source = """
    spark 1
    resource SparkExamples.ThroughMnesia.Group do
      domain SparkExamples.ThroughMnesia
      storage mnesia
      attributes do
        uuid_primary_key :id
        attribute :minimum, :integer
        attribute :parent_id, :uuid
      end
      actions do
        defaults [:read, create: [:minimum, :parent_id]]
        read :with_selected_score do
          argument :score, :integer, allow_nil?: false
          filter expr(exists(selected_tags_alias, score == arg(:score)))
        end
      end
      aggregates do
        count :selected_tag_count, :selected_tags_alias
      end
      relationships do
        has_many :links, SparkExamples.ThroughMnesia.Link do
          destination_attribute :group_id
          read_action :ranked
          read_action_arguments %{floor: 1}
          filter expr(rank >= parent(minimum))
        end
        has_many :tags, SparkExamples.ThroughMnesia.Tag do
          through [:links, :tag]
        end
        has_many :special_tags, SparkExamples.ThroughMnesia.Tag do
          through [:links, :tag]
          filter expr(score < 30)
        end
        has_many :nested_special_tags, SparkExamples.ThroughMnesia.Tag, through: [:special_tags]
        has_many :selected_tags, SparkExamples.ThroughMnesia.Tag do
          through [:links, :tag]
          sort score: :desc
          offset 1
          limit 1
        end
        has_many :selected_tags_alias, SparkExamples.ThroughMnesia.Tag, through: [:selected_tags], public?: true
        has_one :runner_up_tag, SparkExamples.ThroughMnesia.Tag do
          through [:links, :tag]
          sort score: :desc
          offset 1
          public? true
        end
        has_many :selected_tag_owners, SparkExamples.ThroughMnesia.Group, through: [:selected_tags, :owner]
        has_many :strict_tags, SparkExamples.ThroughMnesia.Tag do
          through [:links, :tag]
          filter expr(score > parent(minimum) * 10)
        end
        has_many :nested_strict_tags, SparkExamples.ThroughMnesia.Tag, through: [:strict_tags]
        has_many :low_rank_links, SparkExamples.ThroughMnesia.Link do
          through [:links]
          filter expr(rank < 3)
        end
        has_many :low_rank_tags, SparkExamples.ThroughMnesia.Tag, through: [:low_rank_links, :tag]
        has_many :strict_tag_owners, SparkExamples.ThroughMnesia.Group, through: [:strict_tags, :owner]
        many_to_many :qualifying_tags, SparkExamples.ThroughMnesia.Tag do
          join_relationship :links
          source_attribute_on_join_resource :group_id
          destination_attribute_on_join_resource :tag_id
          filter expr(score > parent(minimum) * 10 and
            (is_nil(actor(:maximum_score)) or score <= actor(:maximum_score)))
        end
        has_many :nested_qualifying_tags, SparkExamples.ThroughMnesia.Tag, through: [:qualifying_tags]
        has_many :subgroups, SparkExamples.ThroughMnesia.Group, destination_attribute: :parent_id
        has_many :subgroup_strict_tag_owners, SparkExamples.ThroughMnesia.Group do
          through [:subgroups, :strict_tags, :owner]
        end
        has_many :subgroup_qualifying_tag_owners, SparkExamples.ThroughMnesia.Group do
          through [:subgroups, :qualifying_tags, :owner]
        end
      end
    end

    resource SparkExamples.ThroughMnesia.Link do
      domain SparkExamples.ThroughMnesia
      storage mnesia
      attributes do
        uuid_primary_key :id
        attribute :group_id, :uuid
        attribute :tag_id, :uuid
        attribute :rank, :integer
      end
      relationships do
        belongs_to :tag, SparkExamples.ThroughMnesia.Tag, define_attribute?: false
      end
      actions do
        defaults [create: [:group_id, :tag_id, :rank]]
        read :ranked do
          argument :floor, :integer, allow_nil?: false
          filter expr(rank >= arg(:floor))
        end
      end
    end

    resource SparkExamples.ThroughMnesia.Tag do
      domain SparkExamples.ThroughMnesia
      storage mnesia
      attributes do
        uuid_primary_key :id
        attribute :score, :integer, public?: true
        attribute :owner_id, :uuid
      end
      relationships do
        belongs_to :owner, SparkExamples.ThroughMnesia.Group, define_attribute?: false
      end
      actions do defaults [:read, create: [:score, :owner_id]] end
      policies do
        policy action(:create) do
          authorize_if always()
        end
        policy action(:read) do
          authorize_if expr(score >= 10 and score != 99)
        end
      end
    end
    """

    domain = SparkExamples.ThroughMnesia
    group = SparkExamples.ThroughMnesia.Group
    link = SparkExamples.ThroughMnesia.Link
    tag = SparkExamples.ThroughMnesia.Tag

    assert [] = Ash.SparkFile.Diagnostics.check([{"through_mnesia.spark", source}])
    Ash.DataLayer.Mnesia.start(domain)

    on_exit(fn ->
      for resource <- [group, link, tag] do
        :mnesia.delete_table(Ash.DataLayer.Mnesia.Info.table(resource))
      end

      for module <- [group, link, tag, domain] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    first = Ash.create!(group, %{minimum: 2})
    second = Ash.create!(group, %{minimum: 3})
    first_tag = Ash.create!(tag, %{score: 20, owner_id: second.id})
    second_tag = Ash.create!(tag, %{score: 30})
    hidden_tag = Ash.create!(tag, %{score: 5})

    for {parent, destination, rank} <- [
          {first, first_tag, 2},
          {first, second_tag, 1},
          {first, hidden_tag, 2},
          {second, first_tag, 2},
          {second, second_tag, 3}
        ] do
      Ash.create!(link, %{group_id: parent.id, tag_id: destination.id, rank: rank})
    end

    parents = [first, second]
    expected = [[first_tag.id], [second_tag.id]]

    assert parents
           |> Ash.load!([:tags], authorize?: true)
           |> Enum.map(fn row -> Enum.map(row.tags, & &1.id) end) == expected

    assert parents
           |> Ash.load!([links: :tag], authorize?: true)
           |> Enum.map(fn row ->
             for %{tag: %{__struct__: ^tag, id: id}} <- row.links, do: id
           end) == expected

    later_tag = Ash.create!(tag, %{score: 25, owner_id: first.id})
    Ash.create!(link, %{group_id: first.id, tag_id: later_tag.id, rank: 2})

    assert %{selected_tags: [%{score: 20}]} =
             Ash.load!(first, :selected_tags, authorize?: true)

    second_id = second.id

    assert %{selected_tags_alias: [%{score: 20}], selected_tag_owners: [%{id: ^second_id}]} =
             Ash.load!(first, [:selected_tags_alias, :selected_tag_owners], authorize?: true)

    first_id = first.id

    assert [%{id: ^first_id}] =
             group
             |> Ash.Query.for_read(:with_selected_score, %{score: 20})
             |> Ash.read!(authorize?: true)

    assert [] ==
             group
             |> Ash.Query.for_read(:with_selected_score, %{score: 25})
             |> Ash.read!(authorize?: true)

    assert [%{selected_tag_count: 1}, %{selected_tag_count: 0}] =
             Ash.load!(parents, :selected_tag_count, authorize?: true)

    require Ash.Expr

    hidden_top = Ash.create!(tag, %{score: 99})
    Ash.create!(link, %{group_id: first.id, tag_id: hidden_top.id, rank: 2})

    assert [%{id: ^first_id}] =
             group
             |> Ash.Query.filter_input(selected_tags_alias: [score: 20])
             |> Ash.read!(authorize?: true)

    assert group
           |> Ash.Query.filter_input(selected_tags_alias: [score: 25])
           |> Ash.read!(authorize?: true) == []

    assert %{runner_up_tag: %{score: 20}} = Ash.load!(first, :runner_up_tag, authorize?: true)

    assert [%{id: ^first_id}] =
             group
             |> Ash.Query.filter_input(runner_up_tag: [score: 20])
             |> Ash.read!(authorize?: true)

    assert group
           |> Ash.Query.filter_input(runner_up_tag: [score: 25])
           |> Ash.read!(authorize?: true) == []

    assert [%{id: ^second_id}] =
             group
             |> Ash.Query.filter_input(runner_up_tag: [score: [is_nil: true]])
             |> Ash.read!(authorize?: true)

    assert [%{id: ^first_id}] =
             group
             |> Ash.Query.filter_input(Ash.Expr.expr(exists(selected_tags_alias, score == 20)))
             |> Ash.read!(authorize?: true)

    assert group
           |> Ash.Query.filter_input(Ash.Expr.expr(exists(selected_tags_alias, score == 25)))
           |> Ash.read!(authorize?: true) == []

    assert [%{id: ^first_id}] =
             group
             |> Ash.Query.filter_input(Ash.Expr.expr(exists(selected_tags_alias, score == 25)))
             |> Ash.read!(authorize?: false)

    assert [
             %{
               special_tags: [_, _],
               nested_special_tags: [_, _],
               strict_tags: [%{score: 25}],
               nested_strict_tags: [%{score: 25}],
               low_rank_tags: [_, _]
             },
             %{
               special_tags: [],
               nested_special_tags: [],
               strict_tags: [],
               nested_strict_tags: [],
               low_rank_tags: []
             }
           ] =
             Ash.load!(
               parents,
               [
                 :special_tags,
                 :nested_special_tags,
                 :strict_tags,
                 :nested_strict_tags,
                 :low_rank_tags
               ],
               authorize?: true
             )

    import Ash.Expr, only: [expr: 1]

    parent_filtered =
      tag
      |> Ash.Query.do_filter(expr(score >= parent(minimum) * 10), parent_stack: [group])
      |> Ash.Query.sort(:score)
      |> Ash.Query.limit(1)

    assert parents
           |> Ash.load!([tags: parent_filtered], authorize?: true)
           |> Enum.map(fn row -> Enum.map(row.tags, & &1.id) end) == expected

    assert parents
           |> Ash.load!([:strict_tag_owners], authorize?: true)
           |> Enum.map(fn row -> Enum.map(row.strict_tag_owners, & &1.id) end) == [[first.id], []]

    outer = Ash.create!(group, %{minimum: 100})
    low = Ash.create!(group, %{minimum: 2, parent_id: outer.id})
    high = Ash.create!(group, %{minimum: 3, parent_id: outer.id})

    for subgroup <- [low, high] do
      Ash.create!(link, %{group_id: subgroup.id, tag_id: later_tag.id, rank: 4})
    end

    assert %{subgroup_strict_tag_owners: [%{id: owner_id}]} =
             Ash.load!(outer, :subgroup_strict_tag_owners, authorize?: true)

    assert owner_id == first.id

    assert parents
           |> Ash.load!(:nested_qualifying_tags, authorize?: true)
           |> Enum.map(fn row -> Enum.map(row.nested_qualifying_tags, & &1.id) end) ==
             [[later_tag.id], []]

    assert %{subgroup_qualifying_tag_owners: [%{id: ^owner_id}]} =
             Ash.load!(outer, :subgroup_qualifying_tag_owners, authorize?: true)

    assert %{subgroup_qualifying_tag_owners: []} =
             Ash.load!(outer, :subgroup_qualifying_tag_owners,
               actor: %{maximum_score: 24},
               authorize?: true
             )
  end

  test "bounded Spark input filters preserve authorization across data layers without joins" do
    source = """
    spark 1
    resource SparkExamples.CrossLayerSelection.Parent do
      domain SparkExamples.CrossLayerSelection
      storage ets
      attributes do uuid_primary_key :id end
      actions do defaults [:read, :create] end
      relationships do
        has_many :children, SparkExamples.CrossLayerSelection.Child do
          destination_attribute :parent_id
        end
        has_one :top_child, SparkExamples.CrossLayerSelection.Child do
          through [:children]
          sort score: :desc
          public? true
        end
      end
    end

    resource SparkExamples.CrossLayerSelection.Child do
      domain SparkExamples.CrossLayerSelection
      storage mnesia
      attributes do
        uuid_primary_key :id
        attribute :parent_id, :uuid
        attribute :score, :integer, public?: true
      end
      actions do defaults [:read, create: [:parent_id, :score]] end
      policies do
        policy action_type(:create) do authorize_if always() end
        policy action_type(:read) do authorize_if expr(score <= 20) end
      end
    end
    """

    assert [] = Ash.SparkFile.Diagnostics.check([{"cross_layer_selection.spark", source}])
    domain = SparkExamples.CrossLayerSelection
    parent_resource = SparkExamples.CrossLayerSelection.Parent
    child_resource = SparkExamples.CrossLayerSelection.Child
    Ash.DataLayer.Mnesia.start(domain)

    previous_join_setting = Application.fetch_env(:ash, :mnesia_ets_join?)

    on_exit(fn ->
      case previous_join_setting do
        {:ok, value} -> Application.put_env(:ash, :mnesia_ets_join?, value)
        :error -> Application.delete_env(:ash, :mnesia_ets_join?)
      end

      :mnesia.delete_table(Ash.DataLayer.Mnesia.Info.table(child_resource))

      for module <- [parent_resource, child_resource, domain] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    Application.put_env(:ash, :mnesia_ets_join?, false)
    refute Ash.DataLayer.data_layer_can?(parent_resource, {:join, child_resource})

    parent = Ash.create!(parent_resource)
    other = Ash.create!(parent_resource)

    for {source, score} <- [{parent, 10}, {parent, 20}, {parent, 40}, {other, 30}] do
      Ash.create!(child_resource, %{parent_id: source.id, score: score})
    end

    assert [%{top_child: %{score: 20}}, %{top_child: nil}] =
             Ash.load!([parent, other], :top_child, authorize?: true)

    require Ash.Expr

    for {score, authorize?, expected} <- [
          {20, true, [parent.id]},
          {10, true, []},
          {40, true, []},
          {30, true, []},
          {40, false, [parent.id]},
          {20, false, []}
        ],
        filter <- [
          [top_child: [score: score]],
          Ash.Expr.expr(exists(top_child, score == ^score))
        ] do
      query = Ash.Query.filter_input(parent_resource, filter)
      assert query.valid?, inspect(query.errors)
      assert Enum.map(Ash.read!(query, authorize?: authorize?), & &1.id) == expected
    end

    assert [%{id: id}] =
             parent_resource
             |> Ash.Query.filter_input(top_child: [score: [is_nil: true]])
             |> Ash.read!(authorize?: true)

    assert id == other.id
  end

  defmodule NativeThroughChild do
    use Ash.Resource, domain: Ash.Test.Domain, data_layer: Ash.DataLayer.Ets

    ets do
      private? true
    end

    attributes do
      uuid_primary_key :id
      attribute :parent_id, :uuid
      attribute :priority, :integer
    end

    relationships do
      belongs_to :qualifying_parent, Ash.SparkFile.RelationshipsTest.NativeThroughParent do
        source_attribute :parent_id
        define_attribute? false
        filter expr(parent(priority) == 2)
      end
    end

    actions do
      defaults [:read, create: [:parent_id, :priority]]

      read :at_least do
        argument :minimum, :integer, allow_nil?: false
        filter expr(priority >= ^arg(:minimum))
      end

      read :at_most do
        argument :maximum, :integer, allow_nil?: false
        filter expr(priority <= ^arg(:maximum))
      end
    end
  end

  defmodule NativeThroughParent do
    use Ash.Resource, domain: Ash.Test.Domain, data_layer: Ash.DataLayer.Ets

    ets do
      private? true
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read, :create]
    end

    relationships do
      has_many :children, NativeThroughChild do
        destination_attribute :parent_id
        read_action :at_least
        read_action_arguments %{minimum: 3}
        filter expr(parent(id) == parent_id)
      end

      has_many :selected, NativeThroughChild, through: [:children]
      has_many :nested, NativeThroughChild, through: [:selected]

      has_many :overridden, NativeThroughChild do
        through [:nested]
        read_action :at_most
        read_action_arguments %{maximum: 2}
        sort priority: :desc
      end

      has_many :nested_override, NativeThroughChild, through: [:overridden]

      has_many :with_maximum, NativeThroughChild do
        through [:nested_override]
        read_action_arguments %{maximum: 1}
      end

      has_many :hidden, NativeThroughChild do
        through [:nested_override]
        filter expr(false)
      end

      has_many :nested_hidden, NativeThroughChild, through: [:hidden]

      has_many :ascending, NativeThroughChild do
        through [:nested_override]
        sort priority: :asc
      end

      has_many :qualifying_parents, NativeThroughParent,
        through: [:nested_override, :qualifying_parent]
    end
  end

  test "nested through loads use the same terminal or overriding read action as native Ash" do
    source = """
    spark 1
    resource SparkExamples.ThroughReads.Child do
      domain SparkExamples.ThroughReads
      storage ets
      ets do private? true end
      attributes do
        uuid_primary_key :id
        attribute :parent_id, :uuid
        attribute :priority, :integer
      end
      relationships do
        belongs_to :qualifying_parent, SparkExamples.ThroughReads.Parent do
          source_attribute :parent_id
          define_attribute? false
          filter expr(parent(priority) == 2)
        end
      end
      actions do
        defaults [:read, create: [:parent_id, :priority]]
        read :at_least do
          argument :minimum, :integer, allow_nil?: false
          filter expr(priority >= ^arg(:minimum))
        end
        read :at_most do
          argument :maximum, :integer, allow_nil?: false
          filter expr(priority <= ^arg(:maximum))
        end
      end
    end

    resource SparkExamples.ThroughReads.Parent do
      domain SparkExamples.ThroughReads
      storage ets
      ets do private? true end
      attributes do uuid_primary_key :id end
      actions do defaults [:read, :create] end
      relationships do
        has_many :children, SparkExamples.ThroughReads.Child do
          read_action :at_least
          read_action_arguments %{minimum: 3}
          filter expr(parent(id) == parent_id)
        end
        has_many :selected, SparkExamples.ThroughReads.Child, through: [:children]
        has_many :nested, SparkExamples.ThroughReads.Child, through: [:selected]
        has_many :overridden, SparkExamples.ThroughReads.Child do
          through [:nested]
          read_action :at_most
          read_action_arguments %{maximum: 2}
          sort priority: :desc
        end
        has_many :nested_override, SparkExamples.ThroughReads.Child, through: [:overridden]

        has_many :with_maximum, SparkExamples.ThroughReads.Child do
          through [:nested_override]
          read_action_arguments %{maximum: 1}
        end
        has_many :hidden, SparkExamples.ThroughReads.Child do
          through [:nested_override]
          filter expr(false)
        end
        has_many :nested_hidden, SparkExamples.ThroughReads.Child, through: [:hidden]
        has_many :ascending, SparkExamples.ThroughReads.Child do
          through [:nested_override]
          sort priority: :asc
        end
        has_many :qualifying_parents, SparkExamples.ThroughReads.Parent, through: [:nested_override, :qualifying_parent]
      end
    end
    """

    modules =
      [{"through_reads.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_through_reads.ex")

    on_exit(fn ->
      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    for {parent_resource, child_resource} <- [
          {NativeThroughParent, NativeThroughChild},
          {SparkExamples.ThroughReads.Parent, SparkExamples.ThroughReads.Child}
        ] do
      parent = Ash.create!(parent_resource)
      other = Ash.create!(parent_resource)

      for parent_id <- [parent.id, other.id], priority <- 1..3 do
        Ash.create!(child_resource, %{parent_id: parent_id, priority: priority})
      end

      assert %{
               children: [%{priority: 3, parent_id: id}],
               selected: [%{priority: 3, parent_id: id}],
               nested: [%{priority: 3, parent_id: id}],
               overridden: [%{priority: 2, parent_id: id}, %{priority: 1, parent_id: id}],
               nested_override: [%{priority: 2, parent_id: id}, %{priority: 1, parent_id: id}],
               ascending: [%{priority: 1, parent_id: id}, %{priority: 2, parent_id: id}]
             } =
               Ash.load!(parent, [
                 :children,
                 :selected,
                 :nested,
                 :overridden,
                 :nested_override,
                 :ascending
               ])

      assert id == parent.id

      assert %{qualifying_parents: [%{id: ^id}]} = Ash.load!(parent, :qualifying_parents)
      assert %{nested_hidden: []} = Ash.load!(parent, :nested_hidden)

      assert %{with_maximum: [%{priority: 1}]} = Ash.load!(parent, :with_maximum)

      higher = Ash.Query.for_read(child_resource, :at_most, %{maximum: 2})

      assert %{with_maximum: [%{priority: 2}, %{priority: 1}]} =
               Ash.load!(parent, with_maximum: higher)

      explicit = Ash.Query.for_read(child_resource, :at_least, %{minimum: 3})
      assert %{nested_override: [%{priority: 3}]} = Ash.load!(parent, nested_override: explicit)
    end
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
