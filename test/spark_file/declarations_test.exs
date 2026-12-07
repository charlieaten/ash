# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.DeclarationsTest do
  use ExUnit.Case, async: false

  defmodule Stamp do
    use Ash.Resource.Change

    def change(changeset, _opts, _context) do
      Ash.Changeset.force_change_attribute(changeset, :status, "published")
    end
  end

  defmodule LoadedTitles do
    use Ash.Resource.Calculation

    @impl true
    def load(_query, opts, _context) do
      case Keyword.fetch(opts, :query) do
        {:ok, query} -> [{Keyword.get(opts, :relationship, :comments), query.()}]
        :error -> []
      end
    end

    @impl true
    def calculate(records, opts, _context) do
      relationship = Keyword.get(opts, :relationship, :comments)

      {:ok,
       Enum.map(records, fn record -> Enum.map(Map.fetch!(record, relationship), & &1.title) end)}
    end
  end

  defmodule Payload do
    defstruct [:name, :data, :label, :enabled?, __spark_metadata__: nil]
  end

  defmodule PayloadExtension do
    @payload %Spark.Dsl.Entity{
      name: :payload,
      target: Payload,
      args: [:name, :data],
      schema: [
        name: [type: :atom, required: true],
        data: [type: :keyword_list, required: true],
        label: [type: :string],
        enabled?: [type: :boolean]
      ]
    }

    use Spark.Dsl.Extension,
      sections: [
        %Spark.Dsl.Section{
          name: :payloads,
          entities: [@payload, %{@payload | name: :attribute}, %{@payload | name: :action}]
        }
      ]
  end

  defmodule RankingOptions do
    @ranking %Spark.Dsl.Section{
      name: :ranking,
      schema: [threshold: [type: :non_neg_integer, required: true]]
    }

    @ranking_labels %Spark.Dsl.Section{
      name: :ranking_labels,
      schema: [featured: [type: :string, required: true]]
    }

    use Spark.Dsl.Extension, sections: [@ranking, @ranking_labels]
  end

  defmodule BundledRanking do
    @bundle %Spark.Dsl.Section{name: :bundle}
    use Spark.Dsl.Extension, sections: [@bundle], add_extensions: [RankingOptions]
  end

  defmodule RegisteredStorageOptions do
    @section %Spark.Dsl.Section{name: :registered_storage_options}
    use Spark.Dsl.Extension, sections: [@section]
  end

  defmodule RegisteredStorage do
    @behaviour Ash.DataLayer

    @section %Spark.Dsl.Section{
      name: :registered_storage,
      schema: [table: [type: :atom, required: true]]
    }

    use Spark.Dsl.Extension, sections: [@section], add_extensions: [RegisteredStorageOptions]

    defdelegate resource_to_query(resource, domain), to: Ash.DataLayer.Ets
    defdelegate can?(resource, feature), to: Ash.DataLayer.Ets
  end

  defmodule ExternalKeys do
    @attribute Ash.Resource.Dsl.sections()
               |> Enum.find(&(&1.name == :attributes))
               |> Map.fetch!(:entities)
               |> Enum.find(&(&1.name == :attribute))

    @patch %Spark.Dsl.Patch.AddEntity{
      section_path: [:attributes],
      entity: %{@attribute | name: :external_key}
    }

    use Spark.Dsl.Extension, dsl_patches: [@patch]
  end

  defmodule AlternateExternalKeys do
    use Spark.Dsl.Extension, dsl_patches: ExternalKeys.dsl_patches()
  end

  defmodule RankedExternalKeys do
    @ranking Enum.find(RankingOptions.sections(), &(&1.name == :ranking))
    @external_key List.first(ExternalKeys.dsl_patches())
    @rank_key %{@external_key | entity: %{@external_key.entity | name: :rank_key}}

    use Spark.Dsl.Extension, sections: [@ranking], dsl_patches: [@external_key, @rank_key]
  end

  defmodule ExternalRankingFragment do
    use Spark.Dsl.Fragment, of: Ash.Resource, extensions: [RankingOptions]

    ranking do
      threshold(20)
    end
  end

  defmodule ReadHooks do
    use Ash.Resource.Preparation

    @impl true
    def prepare(query, _opts, _context) do
      query
      |> Ash.Query.before_transaction(&before_transaction/1)
      |> Ash.Query.before_action(&before_action/1)
      |> Ash.Query.before_action(&prepended_action/1, prepend?: true)
      |> Ash.Query.authorize_results(&authorize_results/2)
      |> Ash.Query.after_action(&after_action/2)
      |> Ash.Query.around_transaction(&around_transaction/2)
      |> Ash.Query.after_transaction(&after_transaction/2, prepend?: true)
    end

    def before_transaction(query), do: note(query, :before_transaction, query)
    def before_action(query), do: note(query, :before_action, query)
    def prepended_action(query), do: note(query, :prepended_action, query)

    def around_transaction(query, run) do
      note(query, :around_start, nil)
      result = run.(query)
      note(query, :around_end, result)
    end

    def authorize_results(query, records) do
      visible = Enum.filter(records, & &1.visible?)
      note(query, :authorize_results, {:ok, visible})
    end

    def after_action(query, records) do
      result = Enum.map(records, &%{&1 | title: String.upcase(&1.title)})
      note(query, :after_action, {:ok, result})
    end

    def after_transaction(query, result), do: note(query, :after_transaction, result)

    defp note(query, stage, result) do
      send(query.context.test_pid, {:read_hook, stage})
      result
    end
  end

  test "a named host preparation installs hooks in the native Ash read lifecycle" do
    source = """
    spark 1
    resource SparkExamples.QueryHooks.Entry do
      domain SparkExamples.QueryHooks
      storage ets
      ets do private? true end
      attributes do
        uuid_primary_key :id
        attribute :title, :string
        attribute :visible?, :boolean
      end
      actions do
        defaults [create: [:title, :visible?]]
        read :read do
          primary? true
          prepare implementation(read_hooks)
        end
      end
    end
    """

    modules =
      [{"query_hooks.spark", source}]
      |> Ash.SparkFile.compile!(bindings: %{"read_hooks" => ReadHooks})
      |> Code.compile_string("generated_query_hooks.ex")

    on_exit(fn ->
      for {module, _} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    child = SparkExamples.QueryHooks.Entry
    Ash.create!(child, %{title: "visible", visible?: true})
    Ash.create!(child, %{title: "hidden", visible?: false})

    assert [%{title: "VISIBLE"}] =
             child
             |> Ash.Query.put_context(:test_pid, self())
             |> Ash.Query.for_read(:read)
             |> Ash.read!()

    assert [
             :around_start,
             :before_transaction,
             :prepended_action,
             :before_action,
             :authorize_results,
             :after_action,
             :after_transaction,
             :around_end
           ] ==
             for(
               {:read_hook, stage} <- elem(Process.info(self(), :messages), 1),
               do: stage
             )
  end

  defmodule ReadQueryFixtures do
    import Ash.Expr
    require Ash.Query

    def visible_titles do
      SparkExamples.ReadQuery.Comment
      |> Ash.Query.new(domain: SparkExamples.ReadQuery.Alternate)
      |> Ash.Query.filter(title != "Hidden comment")
      |> Ash.Query.for_read(:visible, %{listed: true}, authorize?: false, load: [:title])
      |> Ash.Query.filter(listed?: true)
      |> Ash.Query.aggregate(:visible_details, :count, :details,
        query: [filter: expr(title != "Hidden detail")]
      )
      |> Ash.Query.build(aggregate: {:all_details, :count, :details})
      |> Ash.Query.aggregate(:global_details, :count, SparkExamples.ReadQuery.Detail,
        query:
          Ash.Query.build(SparkExamples.ReadQuery.Detail, filter: expr(title == "Extra context"))
      )
      |> Ash.Query.sort(title: :asc)
    end

    def paged_titles do
      SparkExamples.ReadQuery.Comment
      |> Ash.Query.set_arguments(%{discarded: true, excluded: "Omit"})
      |> Ash.Query.delete_argument([:discarded])
      |> Ash.Query.set_argument(:listed, true)
      |> Ash.Query.set_domain(SparkExamples.ReadQuery.Alternate)
      |> Ash.Query.for_read(:paged)
      |> Ash.Query.set_domain(SparkExamples.ReadQuery.Alternate)
      |> Ash.Query.put_context(:spark_page, true)
      |> Ash.Query.load([:details])
      |> Ash.Query.unload([:details])
      |> Ash.Query.sort(:title)
      |> Ash.Query.page(limit: 1, offset: 0, count: true)
    end

    def timed_titles do
      Ash.Query.timeout(SparkExamples.ReadQuery.Comment, :timer.seconds(5))
    end

    def locked_titles do
      Ash.Query.build(SparkExamples.ReadQuery.Comment, lock: :for_update)
    end

    def combined_titles do
      SparkExamples.ReadQuery.Comment
      |> Ash.Query.combination_of([
        Ash.Query.Combination.base(
          filter: expr(listed?),
          calculations: %{part: calc(1, type: :integer)}
        ),
        Elixir.Ash.Query.Combination.union_all(
          filter: expr(title == "Hidden"),
          calculations: %{part: calc(2, type: :integer)}
        ),
        Ash.Query.Combination.except(
          filter: expr(title == "Hidden comment"),
          calculations: %{part: calc(1, type: :integer)}
        ),
        Ash.Query.Combination.union(
          filter: expr(title == "Shown"),
          calculations: %{part: calc(1, type: :integer)}
        ),
        Ash.Query.Combination.intersect(
          filter: expr(title != "Hidden comment"),
          calculations: %{part: calc(if(listed?, do: 1, else: 2), type: :integer)}
        )
      ])
      |> Ash.Query.filter(^combinations(:part) in [1, 2])
      |> Ash.Query.sort(title: :asc)
      |> Ash.Query.ensure_selected([:title])
    end

    def detail_titles do
      Ash.Query.build(
        SparkExamples.ReadQuery.Detail
        |> Ash.Query.filter(title != "Hidden detail")
        |> Ash.Query.filter_input(%{"title" => %{"not_eq" => "Filtered detail"}})
        |> Ash.Query.sort_input("title")
        |> Ash.Query.calculate(:inline_title, :string, expr(title <> "?"))
        |> Ash.Query.load_calculation_as(:headline, :display_title, args: %{suffix: "!"})
        |> Ash.Query.load_calculation_as(:headline, :short_title)
        |> Ash.Query.load_calculation_as(:headline, :long_title, %{suffix: "!!!"}, [])
        |> Ash.Query.load(derived_annotation: {%{as: :tuple_annotation}, [:display_label]})
        |> Ash.Query.load_calculation_as(
          :derived_annotation,
          :aliased_annotation,
          args: %{},
          load_through: [:display_label]
        )
        |> Ash.Query.load_calculation_as(
          :derived_annotation,
          :positional_annotation,
          %{},
          load_through: [:display_label]
        )
        |> Ash.Query.set_context(%{spark_fixture: true})
        |> Ash.Query.offset(1)
        |> Ash.Query.limit(1)
        |> Ash.Query.load([:title])
        |> Ash.Query.build(deselect: [:title])
        |> Ash.Query.ensure_selected([:title, :annotation])
        |> Ash.Query.load_through(:attribute, :annotation, [:display_label]),
        SparkExamples.ReadQuery.Details,
        []
      )
    end

    def unique_detail_titles do
      SparkExamples.ReadQuery.Detail
      |> Ash.Query.limit(1)
      |> Ash.Query.offset(20)
      |> Ash.Query.unset([:limit, :offset])
      |> Ash.Query.distinct(:title)
    end

    def shown_related do
      SparkExamples.Aliases.Related
      |> Ash.Query.filter(title == "Shown")
      |> Ash.Query.ensure_selected([:title])
    end
  end

  defp calculation_load(resource, name) do
    %{calculation: {implementation, opts}} = Ash.Resource.Info.calculation(resource, name)
    implementation.load(Ash.Query.new(resource), opts, %{})
  end

  test "named query loaders work with resources whose interfaces come from nested domain fragments" do
    source = ~S"""
    spark 1
    resource SparkExamples.ReadQuery.Post do
      domain SparkExamples.ReadQuery
      storage ets
      use_options fragments: [SparkExamples.ReadQuery.Calculations]
      ets do private? true end
      actions do
        defaults [:read, create: [:name]]
      end
      attributes do
        uuid_primary_key :id
        attribute :name, :string
      end
      relationships do
        has_many :comments, SparkExamples.ReadQuery.Comment
      end
    end

    fragment SparkExamples.ReadQuery.Calculations for resource do
      calculations do
        calculate :visible_titles, {:array, :string},
          {implementation(loaded_titles), relationship: :comments, query: implementation(visible_titles)}
        calculate :paged_titles, {:array, :string},
          {implementation(loaded_titles), relationship: :comments, query: implementation(paged_titles)}
        calculate :timed_titles, {:array, :string},
          {implementation(loaded_titles), relationship: :comments, query: implementation(timed_titles)}
        calculate :locked_titles, {:array, :string},
          {implementation(loaded_titles), relationship: :comments, query: implementation(locked_titles)}
        calculate :combined_titles, {:array, :string},
          {implementation(loaded_titles), relationship: :comments, query: implementation(combined_titles)}
      end
    end

    resource SparkExamples.ReadQuery.Comment do
      domain SparkExamples.ReadQuery
      storage ets
      ets do private? true end
      actions do
        defaults [:read, create: [:title, :listed?, :post_id]]
        read :visible do
          argument :listed, :boolean, allow_nil?: false
          filter expr(listed? == ^arg(:listed))
        end
        read :paged do
          argument :listed, :boolean, allow_nil?: false
          argument :excluded, :string, allow_nil?: false
          filter expr(listed? == ^arg(:listed) and title != ^arg(:excluded))
          pagination do
            offset? true
            countable true
          end
        end
      end
      attributes do
        uuid_primary_key :id
        attribute :title, :string, public?: true
        attribute :listed?, :boolean
      end
      calculations do
        calculate :detail_titles, {:array, :string},
          {implementation(loaded_titles), relationship: :details, query: implementation(detail_titles)}
        calculate :unique_detail_titles, {:array, :string},
          {implementation(loaded_titles), relationship: :details, query: implementation(unique_detail_titles)}
      end
      use_options fragments: [SparkExamples.ReadQuery.CommentRelationships]
      relationships do
        belongs_to :post, SparkExamples.ReadQuery.Post
      end
    end

    fragment SparkExamples.ReadQuery.CommentRelationships for resource do
      relationships do
        has_many :details, SparkExamples.ReadQuery.Detail
      end
    end

    resource SparkExamples.ReadQuery.Detail do
      domain SparkExamples.ReadQuery.Details
      storage ets
      ets do private? true end
      attributes do
        uuid_primary_key :id
        attribute :title, SparkExamples.ReadQuery.DetailTitle, public?: true
        attribute :annotation, SparkExamples.ReadQuery.Annotation, public?: true
      end
      calculations do
        calculate :headline, :string, expr(title <> ^arg(:suffix)) do
          argument :suffix, :string, default: "."
        end
        calculate :derived_annotation, SparkExamples.ReadQuery.Annotation, expr(annotation)
      end
      actions do defaults [:read, create: [:title, :comment_id, :annotation]] end
      relationships do
        belongs_to :comment, SparkExamples.ReadQuery.Comment
      end
    end

    resource SparkExamples.ReadQuery.Annotation do
      storage embedded
      attributes do attribute :label, :string, public?: true end
      calculations do calculate :display_label, :string, expr(label <> "!") end
    end

    domain SparkExamples.ReadQuery.Alternate do
      use_options validate_config_inclusion?: false
      resources do allow_unregistered? true end
    end

    domain SparkExamples.ReadQuery.Details do
      use_options validate_config_inclusion?: false
      resources do
        resource SparkExamples.ReadQuery.Detail do
          define :list_details, action: :read
        end
      end
    end

    domain SparkExamples.ReadQuery do
      use_options fragments: [SparkExamples.ReadQuery.Interface]
    end

    fragment SparkExamples.ReadQuery.Interface for domain do
      use_options fragments: [SparkExamples.ReadQuery.CommentInterface]
    end

    fragment SparkExamples.ReadQuery.CommentInterface for domain do
      resources do
        resource SparkExamples.ReadQuery.Comment do
          define :list_comments, action: :read
        end
      end
    end
    """

    types = """
    spark 1
    new_type SparkExamples.ReadQuery.DetailTitle do
      subtype_of SparkExamples.ReadQuery.ShortText
    end
    new_type SparkExamples.ReadQuery.ShortText do
      subtype_of :string
      constraints [min_length: 2]
    end
    """

    generated =
      Ash.SparkFile.compile!([{"read_query.spark", source}, {"read_query_types.spark", types}],
        bindings: %{
          "loaded_titles" => LoadedTitles,
          "visible_titles" => &ReadQueryFixtures.visible_titles/0,
          "paged_titles" => &ReadQueryFixtures.paged_titles/0,
          "timed_titles" => &ReadQueryFixtures.timed_titles/0,
          "locked_titles" => &ReadQueryFixtures.locked_titles/0,
          "combined_titles" => &ReadQueryFixtures.combined_titles/0,
          "detail_titles" => &ReadQueryFixtures.detail_titles/0,
          "unique_detail_titles" => &ReadQueryFixtures.unique_detail_titles/0
        }
      )

    modules = Code.compile_string(generated, "generated_read_query.ex")

    posts = SparkExamples.ReadQuery.Post
    comments = SparkExamples.ReadQuery.Comment
    details = SparkExamples.ReadQuery.Detail

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(posts)
      Ash.DataLayer.Ets.stop(comments)
      Ash.DataLayer.Ets.stop(details)

      Enum.each(modules, fn {module, _} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    assert [
             comments:
               %Ash.Query{
                 resource: ^comments,
                 action: %{name: :visible},
                 arguments: %{listed: true},
                 sort: [title: :asc],
                 aggregates: %{visible_details: %{kind: :count}, all_details: %{kind: :count}}
               } = comments_query
           ] =
             calculation_load(posts, :visible_titles)

    post = Ash.create!(posts, %{name: "Sample"})
    shown = Ash.create!(comments, %{title: "Shown", listed?: true, post_id: post.id})
    Ash.create!(comments, %{title: "Hidden", listed?: false, post_id: post.id})
    Ash.create!(comments, %{title: "Hidden comment", listed?: true, post_id: post.id})

    Ash.create!(details, %{
      title: "Extra context",
      comment_id: shown.id,
      annotation: %{label: "Nested"}
    })

    Ash.create!(details, %{title: "Drop first", comment_id: shown.id})
    Ash.create!(details, %{title: "Hidden detail", comment_id: shown.id})
    Ash.create!(details, %{title: "Filtered detail", comment_id: shown.id})

    assert [details: %Ash.Query{context: %{spark_fixture: true}} = details_query] =
             calculation_load(comments, :detail_titles)

    assert [
             %{
               calculations: %{
                 inline_title: "Extra context?",
                 display_title: "Extra context!",
                 short_title: "Extra context.",
                 long_title: "Extra context!!!",
                 tuple_annotation: %{display_label: "Nested!"},
                 aliased_annotation: %{display_label: "Nested!"},
                 positional_annotation: %{display_label: "Nested!"}
               },
               annotation: %{display_label: "Nested!"}
             }
           ] = Ash.read!(details_query)

    assert {:error, %Ash.Error.Invalid{}} =
             Ash.create(details, %{title: "X", comment_id: shown.id})

    assert [%{aggregates: %{visible_details: 3, all_details: 4, global_details: 1}}] =
             Ash.read!(comments_query)

    assert [
             comments:
               %Ash.Query{
                 action: %{name: :paged},
                 arguments: %{listed: true, excluded: "Omit"},
                 context: %{spark_page: true},
                 load: []
               } = paged
           ] = calculation_load(posts, :paged_titles)

    assert paged.domain == SparkExamples.ReadQuery.Alternate
    assert paged.arguments == %{listed: true, excluded: "Omit"}

    assert [comments: %Ash.Query{errors: [%Ash.Error.Invalid.TimeoutNotSupported{}]}] =
             calculation_load(posts, :timed_titles)

    assert %Ash.Page.Offset{results: [%{title: "Hidden comment"}], count: 2, more?: true} =
             Ash.read!(paged)

    assert [
             comments: %Ash.Query{
               errors: [%Ash.Error.Query.LockNotSupported{lock_type: :for_update}]
             }
           ] = calculation_load(posts, :locked_titles)

    assert [comments: combined] = calculation_load(posts, :combined_titles)

    assert Enum.map(combined.combination_of, & &1.type) ==
             [:base, :union_all, :except, :union, :intersect]

    assert [
             %{title: "Hidden", calculations: %{part: 2}},
             %{title: "Shown", calculations: %{part: 1}}
           ] = Ash.read!(combined)

    assert %{combined_titles: ["Hidden", "Shown"]} =
             Ash.get!(posts, post.id, load: [:combined_titles])

    assert %{visible_titles: ["Shown"]} = Ash.get!(posts, post.id, load: [:visible_titles])

    assert %{detail_titles: ["Extra context"]} =
             Ash.get!(comments, shown.id, load: [:detail_titles])

    Ash.create!(details, %{title: "Drop first", comment_id: shown.id})

    assert [details: %Ash.Query{distinct: [title: :asc], limit: nil, offset: 0} = distinct_query] =
             calculation_load(comments, :unique_detail_titles)

    assert Enum.map(Ash.read!(distinct_query), & &1.title) |> Enum.count(&(&1 == "Drop first")) ==
             1

    domain = Ash.Resource.Info.domain(posts)
    assert length(domain.list_comments!()) == 3
  end

  test "direct and piped query construction point authors to a named implementation" do
    for value <- [
          "Ash.Query.new(Example.Comment)",
          "Query.build(Example.Comment, limit: 1)",
          "Example.Comment |> Ash.Query.for_read(:read)",
          "Example.Comment |> Enum.to_list()"
        ] do
      source = """
      spark 1
      alias Ash.Query
      resource Example.HostQuery do
        storage embedded
        calculations do
          calculate :visible, :boolean, {Ash.Resource.Calculation.Literal, value: true},
            load: [comments: #{value}]
        end
      end
      """

      assert [%{file: "host_query.spark", severity: :error, message: message}] =
               Ash.SparkFile.Diagnostics.check([{"host_query.spark", source}])

      assert message =~ "build queries in a named host implementation"
    end

    source = """
    spark 1
    resource Example.PinnedQuery do
      storage embedded
      calculations do
        calculate :count, :integer, expr(count(:comments, query: ^Ash.Query.new(Example.Comment)))
      end
    end
    """

    assert [%{line: 5, message: message}] =
             Ash.SparkFile.Diagnostics.check([{"pinned_query.spark", source}])

    assert message =~ "build queries in a named host implementation"
  end

  test "entity blocks preserve positional keyword data" do
    source = """
    spark 1
    resource SparkExamples.EntityBlock.Options do
      storage embedded
      use_options extensions: [Ash.SparkFile.DeclarationsTest.PayloadExtension]

      attributes do
        attribute :title, :string do
          public? true
          description "Title"
        end
        attribute :note, :string do
          description "Note"
        end
      end

      actions do
        read :search do
          public? true
          argument :topic, :string do
            allow_nil? false
            description "Search topic"
          end
        end
      end

      payloads do
        payload :first, [key: :data] do
          label "Data"
        end
        payload :second, [key: :data] do
          label "Options"
          enabled? true
        end
        attribute :extension_attribute, [scope: :extension] do
          label "Extension"
        end
        action :extension_action, [scope: :extension] do
          label "Action"
        end
      end
    end
    """

    modules =
      [{"entity_block_options.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_entity_block_options.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    resource = SparkExamples.EntityBlock.Options
    assert %{public?: true, description: "Title"} = Ash.Resource.Info.attribute(resource, :title)
    assert %{description: "Note"} = Ash.Resource.Info.attribute(resource, :note)

    assert %{arguments: [%{allow_nil?: false, description: "Search topic"}]} =
             Ash.Resource.Info.action(resource, :search)

    assert [
             %Payload{data: [key: :data], label: "Data"},
             %Payload{data: [key: :data], label: "Options", enabled?: true},
             %Payload{name: :extension_attribute, data: [scope: :extension]},
             %Payload{name: :extension_action, data: [scope: :extension], label: "Action"}
           ] = Spark.Dsl.Extension.get_entities(resource, [:payloads])
  end

  test "schema discovery uses explicitly selected extensions before lowering any sections" do
    source = """
    spark 1
    resource SparkExamples.Declarations.Ranked do
        domain SparkExamples.Declarations.Ranking
        storage ets
        ranking do threshold 10 end
        attributes do uuid_primary_key :id end
        actions do defaults [read] end
        use_options do extensions [Ash.SparkFile.DeclarationsTest.RankingOptions] end
    end
    """

    modules =
      [{"ranking.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_ranking.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    assert Spark.Dsl.Extension.get_opt(SparkExamples.Declarations.Ranked, [:ranking], :threshold) ==
             10
  end

  test "project extensions enable natural sections only for the resources that declare them" do
    source = """
    spark 1
    resource SparkExamples.Declarations.Featured do
        domain SparkExamples.Declarations.ExtensionDomain
        storage ets
        attributes do uuid_primary_key :id end
        ranking do threshold 12 end
        actions do defaults [read] end
    end
    resource SparkExamples.Declarations.Unranked do
        domain SparkExamples.Declarations.ExtensionDomain
        attributes do uuid_primary_key :id end
        actions do defaults [read] end
    end
    """

    modules =
      [{"featured.spark", source}]
      |> Ash.SparkFile.compile!(extensions: [resource: [RankingOptions]])
      |> Code.compile_string("generated_featured.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    featured = SparkExamples.Declarations.Featured
    assert Spark.Dsl.Extension.get_opt(featured, [:ranking], :threshold) == 12
    assert RankingOptions in Spark.extensions(featured)
    refute RankingOptions in Spark.extensions(SparkExamples.Declarations.Unranked)
  end

  test "the direct owner of a section takes precedence over an extension bundle" do
    source = """
    spark 1
    resource Example.Ranked do
        domain none
        ranking do threshold 10 end
    end
    """

    generated =
      Ash.SparkFile.compile!([{"bundle.spark", source}],
        extensions: [resource: [BundledRanking, RankingOptions]]
      )

    assert generated =~ "extensions: Ash.SparkFile.DeclarationsTest.RankingOptions"
    refute generated =~ "BundledRanking"
  end

  test "registered data layers become the resource data layer when used as a section" do
    source = """
    spark 1
    resource SparkExamples.Declarations.RegisteredStorage do
        domain none
        registered_storage do table articles end
        attributes do
            uuid_primary_key :id
        end
    end
    """

    extensions = [resource: [RegisteredStorage]]
    prefix = "spark 1\nresource Example.Storage do\n  "

    candidates = Ash.SparkFile.Completion.items(prefix, extensions)
    assert Enum.any?(candidates, &(&1.label == "registered_storage"))
    assert Enum.any?(candidates, &(&1.label == "registered_storage_options"))

    for {body, registered} <- [{prefix, []}, {prefix <> "storage ets\n  ", extensions}] do
      refute Enum.any?(Ash.SparkFile.Completion.items(body, registered), fn item ->
               item.label in ["registered_storage", "registered_storage_options"]
             end)
    end

    assert_raise CompileError, ~r/unknown resource section 'registered_storage'/, fn ->
      Ash.SparkFile.compile!([{"registered_storage.spark", source}])
    end

    modules =
      [{"registered_storage.spark", source}]
      |> Ash.SparkFile.compile!(extensions: extensions)
      |> Code.compile_string("registered_storage.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    resource = SparkExamples.Declarations.RegisteredStorage
    assert Ash.Resource.Info.data_layer(resource) == RegisteredStorage
    assert Spark.Dsl.Extension.get_opt(resource, [:registered_storage], :table) == :articles
  end

  test "only resources that use a patched attribute enable its extension" do
    fixture = Path.join([__DIR__, "fixtures", "patched_attributes.spark"])

    assert {generated, _locations} =
             Ash.SparkFile.compile_with_locations!([{fixture, File.read!(fixture)}],
               extensions: [resource: [ExternalKeys]]
             )

    assert Enum.any?(
             Ash.SparkFile.Completion.items(
               "spark 1\nresource Example.Post do\n  attributes do\n    ",
               resource: [ExternalKeys]
             ),
             &(&1.label == "external_key")
           )

    assert generated =~ "external_key"

    modules =
      [{fixture, File.read!(fixture)}]
      |> Ash.SparkFile.compile!(extensions: [resource: [ExternalKeys]])
      |> Code.compile_string("generated_patched_attributes.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    article = SparkExamples.PatchedAttributes.Article
    assert ExternalKeys in Spark.extensions(article)
    assert ExternalKeys not in Spark.extensions(SparkExamples.PatchedAttributes.StandardArticle)
    assert %{source_id: "source-42"} = Ash.create!(article, %{source_id: "source-42"})

    inherited = SparkExamples.PatchedAttributes.InheritedArticle
    assert %{external_id: "external-42"} = Ash.create!(inherited, %{external_id: "external-42"})
  end

  test "ambiguous patched attributes report the declaration line" do
    fixture = Path.join([__DIR__, "fixtures", "patched_attributes.spark"])

    error =
      assert_raise CompileError, ~r/ambiguous resource declaration 'external_key'/, fn ->
        Ash.SparkFile.compile!([{fixture, File.read!(fixture)}],
          extensions: [resource: [ExternalKeys, AlternateExternalKeys]]
        )
      end

    assert error.file == fixture
    assert error.line == 24
  end

  test "a later patch disambiguates earlier sections and entities in any declaration order" do
    ranking = "ranking do threshold 11 end"

    attributes = """
    attributes do
      uuid_primary_key :id
      external_key :external_id, :string
      rank_key :rank_id, :string
    end
    """

    reversed = """
    attributes do
      uuid_primary_key :id
      rank_key :rank_id, :string
      external_key :external_id, :string
    end
    """

    for {body, suffix} <- [
          {[ranking, attributes], "SectionFirst"},
          {[reversed, ranking], "PatchFirst"}
        ] do
      name = "SparkExamples.RankedExternalKeys." <> suffix

      source = """
      spark 1
      resource #{name} do
        domain nil
        storage embedded
        #{Enum.join(body, "\n")}
      end
      """

      modules =
        [{"ranked.spark", source}]
        |> Ash.SparkFile.compile!(
          extensions: [resource: [RankingOptions, AlternateExternalKeys, RankedExternalKeys]]
        )
        |> Code.compile_string("generated_ranked_external_keys.ex")

      on_exit(fn ->
        Enum.each(modules, fn {module, _binary} ->
          :code.purge(module)
          :code.delete(module)
        end)
      end)

      module = Module.concat([name])
      assert RankedExternalKeys in Spark.extensions(module)
      refute RankingOptions in Spark.extensions(module)
      refute AlternateExternalKeys in Spark.extensions(module)
      assert Spark.Dsl.Extension.get_opt(module, [:ranking], :threshold) == 11
      assert Ash.Resource.Info.attribute(module, :external_id)
      assert Ash.Resource.Info.attribute(module, :rank_id)
    end
  end

  test "resource and domain fragments discover project extensions from their sections" do
    fixture = Path.join([__DIR__, "fixtures", "extension_fragments.spark"])

    modules =
      [{fixture, File.read!(fixture)}]
      |> Ash.SparkFile.compile!(
        extensions: [domain: [RankingOptions], resource: [RankingOptions]]
      )
      |> Code.compile_string("generated_extension_fragments.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    domain = SparkExamples.FragmentRanking
    resource = SparkExamples.FragmentRanking.Post

    assert Ash.Domain.Info.resources(domain) == [resource]
    assert RankingOptions in Spark.extensions(domain)
    assert RankingOptions in Spark.extensions(resource)
    assert Spark.Dsl.Extension.get_opt(domain, [:ranking], :threshold) == 20
    assert Spark.Dsl.Extension.get_opt(resource, [:ranking], :threshold) == 12
  end

  test "consumers can declare sections supplied by attached fragments" do
    fixture = Path.join([__DIR__, "fixtures", "inherited_extensions.spark"])

    modules =
      [{fixture, File.read!(fixture)}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_inherited_extensions.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    assert SparkExamples.FragmentInheritance.Ranking.opts()[:extensions] == [RankingOptions]

    assert SparkExamples.FragmentInheritance.ExternalRanking.opts()[:extensions] == [
             RankingOptions
           ]

    for {module, label, threshold} <- [
          {SparkExamples.FragmentInheritance.LocalPost, "Local feature", 10},
          {SparkExamples.FragmentInheritance.ExternalPost, "External feature", 20},
          {SparkExamples.FragmentInheritance, "Domain feature", 30}
        ] do
      assert RankingOptions in Spark.extensions(module)
      assert Spark.Dsl.Extension.get_opt(module, [:ranking_labels], :featured) == label
      assert Spark.Dsl.Extension.get_opt(module, [:ranking], :threshold) == threshold
    end
  end

  test "native Ash forms and Spark shorthands can share one resource" do
    fixture = Path.join([__DIR__, "fixtures", "policy_fields.spark"])

    modules =
      [{fixture, File.read!(fixture)}]
      |> Ash.SparkFile.compile!(bindings: %{"posts:stamp" => Stamp})
      |> Code.compile_string("generated_native.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    domain = SparkExamples.Declarations.Native
    resource = SparkExamples.Declarations.Native.Post

    assert [%Ash.Policy.Policy{description: "Suspended actors cannot use this domain"}] =
             Ash.Policy.Info.policies(domain)

    assert {:error, %Ash.Error.Forbidden{}} =
             apply(domain, :publish, [%{title: "Blocked"}, [actor: %{suspended?: true}]])

    assert {:ok, %{status: "published"}} =
             apply(domain, :publish, [%{title: "Native"}, [actor: %{suspended?: false}]])

    publish = Ash.Resource.Info.action(resource, :publish)

    assert %Ash.Resource.Validation{where: [{Ash.Resource.Validation.Present, validation_opts}]} =
             Enum.find(publish.changes, &match?(%Ash.Resource.Validation{}, &1))

    assert validation_opts[:attributes] == [:title]

    assert Enum.any?(publish.changes, fn
             %Ash.Resource.Change{
               change: {Ash.Resource.Change.SetAttribute, opts},
               where: [{Ash.Resource.Validation.Present, condition_opts}]
             } ->
               opts[:attribute] == :status and condition_opts[:attributes] == [:title]

             _ ->
               false
           end)

    query = Ash.Query.for_read(resource, :list)

    assert {:ok, %Ash.Page.Offset{results: []}} =
             Ash.read(query, page: [limit: 1], authorize?: true, actor: %{suspended?: true})

    assert %Ash.Page.Offset{results: [%{title: "Native", secret: %Ash.ForbiddenField{}}]} =
             Ash.read!(query, page: [limit: 1], authorize?: true)

    assert %Ash.Page.Offset{results: [%{title: "Native", secret: "internal"}]} =
             Ash.read!(query, page: [limit: 1], authorize?: true, actor: %{role: :moderator})

    assert %Ash.Resource.Actions.Read{pagination: %{offset?: true}} =
             Ash.Resource.Info.action(resource, :list)

    for title <- ["Zulu", "Alpha"] do
      assert {:ok, _} = apply(domain, :publish, [%{title: title}])
    end

    feed = Ash.Query.for_read(resource, :feed)

    assert %Ash.Page.Keyset{
             results: [%{title: "Alpha"}, %{title: "Native"}],
             count: 3,
             limit: 2,
             more?: true
           } = Ash.read!(feed)

    assert %Ash.Page.Keyset{results: [%{title: "Alpha"}, %{title: "Native"}], limit: 2} =
             page = Ash.read!(feed, page: [limit: 100])

    assert %Ash.Page.Keyset{results: [%{title: "Zulu"}], more?: false} =
             Ash.page!(page, :next)

    assert Ash.Policy.Authorizer in Ash.Resource.Info.authorizers(resource)

    post = Ash.create!(resource, %{title: "Spark"}, action: :publish, authorize?: false)
    assert Ash.calculate!(post, :labeled_status) == "Spark: published"
  end

  test "Ash helpers compose nested calls inside bare declarations" do
    source = """
    spark 1
    alias Ash.Resource.Validation.Builtins, as: Checks
    resource SparkExamples.Declarations.NestedHelpers do
        storage embedded
        attributes do
            attribute :status, :string
            attribute :copied_status, :string
        end
        actions do
            create :draft do
                argument :next_status, :string, allow_nil?: false
                change set_attribute(:status, arg(:next_status))
                change set_attribute(:copied_status, arg(:next_status))
                validate negate(Checks.absent(:status))
            end
        end
    end
    """

    modules =
      [{"nested_helpers.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_nested_helpers.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    resource = SparkExamples.Declarations.NestedHelpers

    assert %{status: "draft", copied_status: "draft"} =
             Ash.create!(resource, %{next_status: "draft"}, action: :draft, authorize?: false)
  end

  test "relative module references lower against each enclosing declaration" do
    source = """
    spark 1
    resource SparkExamples.Declarations.Relative do
        storage ets
        domain __MODULE__.Blog
        use_options fragments: [__MODULE__.Links]
        attributes do
            uuid_primary_key :id
            attribute :metadata, __MODULE__.Metadata, default: %__MODULE__.Metadata{title: "Draft"}
            attribute :spelling, :string, default: "__MODULE__.Metadata"
        end
        calculations do
            calculate :metadata_module, :atom, expr(^__MODULE__.Metadata)
            calculate :metadata_title, :string, expr(%__MODULE__.Metadata{title: "Computed"}[:title])
        end
        actions do defaults [:read, :create] end
    end

    fragment SparkExamples.Declarations.Relative.Links for resource do
        relationships do
            belongs_to :note, __MODULE__.
                Note
        end
    end

    resource SparkExamples.Declarations.Relative.Links.Note do
        storage ets
        domain SparkExamples.Declarations.Relative.Blog
        attributes do uuid_primary_key :id end
        actions do defaults [:read] end
    end

    typed_struct SparkExamples.Declarations.Relative.Metadata do
        typed_struct do
            field :title, :string
            field :tag, __MODULE__.Tag
        end
    end

    typed_struct SparkExamples.Declarations.Relative.Metadata.Tag do
        typed_struct do field :label, :string end
    end
    """

    modules =
      [{"relative_modules.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_relative_modules.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    alias SparkExamples.Declarations.Relative

    assert Ash.Resource.Info.domain(Relative) == Relative.Blog
    assert Relative in Ash.Domain.Info.resources(Relative.Blog)
    assert Ash.Resource.Info.relationship(Relative, :note).destination == Relative.Links.Note
    assert Ash.Resource.Info.attribute(Relative, :metadata).type == Relative.Metadata
    assert Ash.TypedStruct.Info.field(Relative.Metadata, :tag).type == Relative.Metadata.Tag
    assert Ash.calculate!(Relative, :metadata_module) == Relative.Metadata
    assert Ash.calculate!(Relative, :metadata_title) == "Computed"

    assert %{
             metadata: %{__struct__: Relative.Metadata, title: "Draft"},
             spelling: "__MODULE__.Metadata"
           } =
             Ash.create!(Relative, %{})
  end

  test "generated resources can join a domain that is authored in Elixir" do
    fixture = Path.join([__DIR__, "fixtures", "external_domain.spark"])

    existing = """
    defmodule SparkExamples.Declarations.External do
      use Ash.Domain, validate_config_inclusion?: false

      resources do
        resource SparkExamples.Declarations.External.Post do
          define :add, action: :create
        end

        resource SparkExamples.Declarations.External.Draft do
          define :add_draft, action: :create
        end
      end
    end
    """

    generated = Ash.SparkFile.compile!([{fixture, File.read!(fixture)}])
    refute generated =~ "defmodule SparkExamples.Declarations.External do"

    modules = Code.compile_string(generated <> "\n" <> existing, "generated_external.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    domain = SparkExamples.Declarations.External
    assert Ash.Resource.Info.domain(SparkExamples.Declarations.External.Post) == domain
    assert {:ok, %{title: "Shared"}} = apply(domain, :add, [%{title: "Shared"}])
    assert Ash.Resource.Info.domain(SparkExamples.Declarations.External.Draft) == domain
    assert {:ok, %{title: "Draft"}} = apply(domain, :add_draft, [%{title: "Draft"}])
    assert Ash.Resource.Info.domain(SparkExamples.Declarations.External.Note) == nil
  end

  test "embedded resources keep their declared domain without joining its resource list" do
    source = """
    spark 1
    resource SparkExamples.EmbeddedDomains.Note do
        domain SparkExamples.EmbeddedDomains
        storage embedded
        attributes do
            attribute :text, :string, public?: true
        end
    end

    resource SparkExamples.EmbeddedDomains.Snapshot do
        domain SparkExamples.EmbeddedDomains.Snapshots
        use_options fragments: [SparkExamples.EmbeddedDomains.EmbeddedStorage]
    end

    fragment SparkExamples.EmbeddedDomains.EmbeddedStorage for resource do
        use_options data_layer: embedded
    end

    resource SparkExamples.EmbeddedDomains.Post do
        domain SparkExamples.EmbeddedDomains
        storage ets
        attributes do
            uuid_primary_key :id
            attribute :note, SparkExamples.EmbeddedDomains.Note, public?: true
        end
        actions do
            default_accept [:note]
            defaults [:create]
        end
    end
    """

    modules =
      [{"embedded_domains.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_embedded_domains.ex")

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(SparkExamples.EmbeddedDomains.Post)

      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    alias SparkExamples.EmbeddedDomains

    assert Ash.Resource.Info.embedded?(EmbeddedDomains.Note)
    assert Ash.Resource.Info.domain(EmbeddedDomains.Note) == EmbeddedDomains
    assert Ash.Domain.Info.resources(EmbeddedDomains) == [EmbeddedDomains.Post]
    assert Ash.Resource.Info.embedded?(EmbeddedDomains.Snapshot)
    assert Ash.Resource.Info.domain(EmbeddedDomains.Snapshot) == EmbeddedDomains.Snapshots
    assert Ash.Domain.Info.resources(EmbeddedDomains.Snapshots) == []

    assert %{note: %{__struct__: EmbeddedDomains.Note, text: "Draft"}} =
             Ash.create!(EmbeddedDomains.Post, %{note: %{text: "Draft"}})
  end

  test "inline and block use options compile through the native DSL" do
    source = """
    spark 1
    domain SparkExamples.Declarations.InlineOptions do
        use_options validate_config_inclusion?: false
        resources do
            resource SparkExamples.Declarations.InlineOptions.Post
        end
    end
    resource SparkExamples.Declarations.InlineOptions.Post do
        use_options do
            domain SparkExamples.Declarations.InlineOptions
            data_layer Ash.DataLayer.Ets
            primary_read_warning? false
        end
        attributes do
            uuid_primary_key :id
        end
    end
    """

    modules =
      [{"inline_options.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_inline_options.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    domain = SparkExamples.Declarations.InlineOptions
    resource = SparkExamples.Declarations.InlineOptions.Post
    assert Ash.Resource.Info.domain(resource) == domain
    assert Ash.Resource.Info.data_layer(resource) == Ash.DataLayer.Ets
    assert resource in Ash.Domain.Info.resources(domain)
    assert Spark.Dsl.Extension.get_persisted(resource, :primary_read_warning?) == false
  end

  test "a domain use option cannot silently contradict a domain declaration" do
    source = """
    spark 1
    resource Example.Article do
        domain Example.Blog
        use_options do domain Example.Reviews end
    end
    """

    error =
      assert_raise CompileError, ~r/conflicting domain declaration and use_options domain/, fn ->
        Ash.SparkFile.compile!([{"conflicting_domain.spark", source}])
      end

    assert error.file == "conflicting_domain.spark"
    assert error.line == 3
  end

  test "core storage shorthand and host bindings select data layers through Ash" do
    fixture = Path.join([__DIR__, "fixtures", "simple_storage.spark"])

    modules =
      [{fixture, File.read!(fixture)}]
      |> Ash.SparkFile.compile!(bindings: %{"example-data-layer" => Ash.DataLayer.Simple})
      |> Code.compile_string("generated_simple_storage.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    entry = SparkExamples.SimpleStorage.Entry
    bound_entry = SparkExamples.SimpleStorage.BoundEntry
    assert Ash.DataLayer.data_layer(entry) == Ash.DataLayer.Simple
    assert Ash.DataLayer.data_layer(bound_entry) == Ash.DataLayer.Simple

    first = Ash.create!(entry, %{title: "First"})
    second = Ash.create!(entry, %{title: "Second"})

    query =
      entry
      |> Ash.Query.for_read(:by_title, %{title: "Second"})
      |> Ash.DataLayer.Simple.set_data([first, second])

    assert [selected] = Ash.read!(query)
    assert selected.id == second.id
  end

  test "data layer sections cannot silently contradict explicit resource storage" do
    source = """
    spark 1
    resource SparkExamples.Declarations.Conflicting do
        domain SparkExamples.Declarations
        storage ets
        dsl do
            mnesia do table inconsistent end
        end
    end
    """

    error =
      assert_raise CompileError, ~r/conflicting data_layer options/, fn ->
        Ash.SparkFile.compile!([{"conflicting.spark", source}])
      end

    assert error.file == "conflicting.spark"
    assert error.line == 6
  end

  test "section blocks run through the native Ash setters" do
    source = """
    spark 1
    resource SparkExamples.Declarations.InlineSection do
      domain SparkExamples.Declarations.InlineSectionDomain
      storage ets
      ets do private? true end
      resource do
        description "Block description"
        short_name inline_section
      end
      attributes do uuid_primary_key :id end
      actions do defaults [read] end
    end
    """

    modules =
      [{"inline_sections.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_inline_sections.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    resource = SparkExamples.Declarations.InlineSection
    assert Ash.DataLayer.Ets.Info.private?(resource)
    assert Ash.Resource.Info.description(resource) == "Block description"
    assert Ash.Resource.Info.short_name(resource) == :inline_section
  end

  test "core sections compile with typed options and named host implementations" do
    source = """
    spark 1
    resource SparkExamples.Declarations.Post do
        domain SparkExamples.Declarations
        storage ets
        dsl do
            resource do
                base_filter [status: [not_eq: "draft"]]
                default_context %{
                    visibility: %{42 => %{{:locale, "en"} => "Spark"},
                        "preferred-title" => "Spark", source: :generated}
                }
            end
            attributes do
                uuid_primary_key :id
                attribute :title, :string do
                    constraints [min_length: 2, match: regex("^[A-Z]")]
                    allow_nil? false
                end
                attribute :status, :string, default: "draft"
            end
            actions do
                defaults [read]
                read :matching_title do
                    filter expr(title == context([:visibility, "preferred-title"]))
                end
                read :by_context_key do
                    filter expr(title == ^Ash.Expr.context([:visibility, 42, {:locale, "en"}]))
                end
                read :by_actor_key do
                    filter expr(id == ^actor([:accounts, 42, {:scope, :team}]))
                end
                read :by_title_arg do
                    argument :lookup, :string, allow_nil?: false
                    filter expr(title == arg("lookup"))
                end
                read :by_actor do
                    filter [id: actor(:id)]
                end
                read :by_title_map do
                    argument :lookup, :string, allow_nil?: false
                    filter %{"title" => [eq: arg(:lookup)]}
                end
                create :draft do accept [title] end
                create :publish do
                    accept [title]
                    validate present([title, status], at_least: 1)
                    change implementation(stamp)
                end
            end
            calculations do
                calculate :published, :boolean, expr(status != "draft")
            end
        end
    end
    domain SparkExamples.Declarations do
        dsl do
            domain do
                description "Posts from Spark files"
            end
            resources do
                resource SparkExamples.Declarations.Post do
                    define :publish, action: publish
                end
            end
        end
    end
    reactor SparkExamples.Declarations.Publish do
        input :title
        ash do
            default_domain SparkExamples.Declarations
        end
        create :create_post, SparkExamples.Declarations.Post, publish do
            inputs %{title: input(title)}
        end
        return create_post
    end
    """

    generated =
      Ash.SparkFile.compile!([{"declarations.spark", source}], bindings: %{"stamp" => Stamp})

    modules = Code.compile_string(generated, "generated_declarations.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    domain = SparkExamples.Declarations
    resource = SparkExamples.Declarations.Post

    assert Ash.Domain.Info.resources(domain) == [resource]
    assert Ash.Domain.Info.description(domain) == "Posts from Spark files"
    assert {:error, %Ash.Error.Invalid{}} = apply(domain, :publish, [%{title: "x"}])
    assert {:ok, record} = apply(domain, :publish, [%{title: "Spark"}])
    assert record.status == "published"
    assert Ash.load!(record, :published).published

    id = record.id
    Ash.create!(resource, %{title: "Spark"}, action: :draft)
    assert [%{id: ^id}] = Ash.read!(resource)

    assert %{visibility: %{"preferred-title" => "Spark", source: :generated}} =
             Ash.Changeset.new(resource).context

    assert %{visibility: %{"preferred-title" => "Spark", source: :generated}} =
             Ash.Query.new(resource).context

    assert [%{id: ^id}] = resource |> Ash.Query.for_read(:matching_title) |> Ash.read!()
    assert [%{id: ^id}] = resource |> Ash.Query.for_read(:by_context_key) |> Ash.read!()

    assert [%{id: ^id}] =
             resource
             |> Ash.Query.for_read(:by_actor_key, %{},
               actor: %{accounts: %{42 => %{{:scope, :team} => id}}}
             )
             |> Ash.read!()

    assert [%{id: ^id}] =
             resource |> Ash.Query.for_read(:by_title_arg, %{lookup: "Spark"}) |> Ash.read!()

    assert [%{id: ^id}] =
             resource |> Ash.Query.for_read(:by_actor, %{}, actor: %{id: id}) |> Ash.read!()

    assert [] ==
             resource
             |> Ash.Query.for_read(:by_actor, %{}, actor: %{id: Ash.UUID.generate()})
             |> Ash.read!()

    assert [%{id: ^id}] =
             resource |> Ash.Query.for_read(:by_title_map, %{lookup: "Spark"}) |> Ash.read!()

    assert [] =
             resource
             |> Ash.Query.set_context(%{visibility: %{"preferred-title" => "Another title"}})
             |> Ash.Query.for_read(:matching_title)
             |> Ash.read!()

    assert {:ok, %{title: "From Reactor", status: "published"}} =
             Reactor.run(SparkExamples.Declarations.Publish, %{title: "From Reactor"})
  end

  def metadata_label(_changeset, record, _context) do
    {:ok, Ash.Resource.put_metadata(record, :label, "published")}
  end

  test "native timestamp and UUID declarations compose with typed action metadata" do
    source = """
    spark 1
    resource SparkExamples.Declarations.Metadata do
      domain SparkExamples.Declarations.MetadataDomain
      storage ets
      attributes do
        uuid_v7_primary_key :id, constraints: [strict?: true]
        create_timestamp :created_at, public?: true
        update_timestamp :modified_at do
          public? true
        end
      end
      actions do
        create :publish do
          accept []
          metadata :label, :string, allow_nil?: false, constraints: [min_length: 1]
          change after_action(implementation("metadata:label"))
        end
      end
    end
    """

    modules =
      [{"metadata.spark", source}]
      |> Ash.SparkFile.compile!(bindings: %{"metadata:label" => &__MODULE__.metadata_label/3})
      |> Code.compile_string("generated_metadata.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    resource = SparkExamples.Declarations.Metadata

    assert [
             %Ash.Resource.Actions.Metadata{
               name: :label,
               type: Ash.Type.String,
               allow_nil?: false
             }
           ] =
             Ash.Resource.Info.action(resource, :publish).metadata

    result = resource |> Ash.Changeset.for_create(:publish, %{}) |> Ash.create!()
    assert match?(<<_::48, 7::4, _::76>>, Ash.UUIDv7.decode(result.id))
    assert %DateTime{} = result.created_at
    assert %DateTime{} = result.modified_at
    assert Ash.Resource.get_metadata(result, :label) == "published"
  end

  defmodule AddMiddlewareResult do
    @behaviour Reactor.Middleware

    @impl true
    def complete(result, _context), do: {:ok, Map.put(result, :middleware, :ran)}
  end

  defmodule NativeMiddlewareWorkflow do
    use Reactor

    middlewares do
      middleware AddMiddlewareResult, description: "Adds a marker"
    end

    collect :result do
      argument :value, value(:ready)
    end
  end

  test "a nested section of the top-level Reactor DSL runs native middleware" do
    source = """
    spark 1
    reactor SparkExamples.Declarations.MiddlewareWorkflow do
      middlewares do
        middleware #{inspect(AddMiddlewareResult)} do
          description "Adds a marker"
        end
      end
      collect :result do
        argument :value, value(:ready)
      end
    end
    """

    modules =
      [{"middleware.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string()

    on_exit(fn ->
      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    reactor = SparkExamples.Declarations.MiddlewareWorkflow

    assert %{module: AddMiddlewareResult, description: "Adds a marker"} =
             Enum.find(
               Reactor.Info.reactor_middlewares(reactor),
               &(&1.module == AddMiddlewareResult)
             )

    assert Reactor.run(NativeMiddlewareWorkflow) == {:ok, %{value: :ready, middleware: :ran}}
    assert Reactor.run(reactor) == Reactor.run(NativeMiddlewareWorkflow)

    invalid = String.replace(source, "description", "descripton")

    assert [%{severity: :error, line: 5, column: 6, end_column: 16, message: message}] =
             Ash.SparkFile.Diagnostics.check([{"middleware.spark", invalid}])

    assert message =~ "descripton"
    assert message =~ "middleware"
  end

  test "generates typed structs, signals, and embedded resources" do
    source = """
    spark 1
    typed_struct SparkExamples.Declarations.Label do
        typed_struct do
            field :value, :string, allow_nil?: false
        end
    end
    signals SparkExamples.Declarations.Events do
        signals do
            signal :liked do
                argument :comment_id, :uuid, allow_nil?: false
            end
        end
    end
    resource SparkExamples.Declarations.Embed do
        storage embedded
        dsl do
            attributes do
                attribute :label, SparkExamples.Declarations.Label
            end
        end
    end
    """

    modules =
      [{"other.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_other.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    assert %{value: "Spark"} = apply(SparkExamples.Declarations.Label, :new!, [%{value: "Spark"}])
    assert Ash.Resource.Info.embedded?(SparkExamples.Declarations.Embed)

    assert Ash.Resource.Info.attribute(SparkExamples.Declarations.Embed, :label).type ==
             SparkExamples.Declarations.Label
  end

  defmodule Elixir.SparkExamples.RemoteCallbacks.Entry.Functions do
    def draft, do: "Draft"
    def updated, do: "Updated"
    def uppercase(title), do: String.upcase(title)

    def begin(changeset, _context),
      do: Ash.Changeset.force_change_attribute(changeset, :status, "Ready")

    def stamp(changeset, _context) do
      status = Ash.Changeset.get_attribute(changeset, :status)
      Ash.Changeset.force_change_attribute(changeset, :status, status <> " and published")
    end

    def mark_transaction(_changeset, {:ok, record}, _context),
      do: {:ok, %{record | status: record.status <> "!"}}

    def mark_transaction(_changeset, {:error, error}, _context), do: {:error, error}

    def reading(query, _context), do: Ash.Query.put_context(query, :reading, true)

    def loaded(query, records, _context) do
      {:ok,
       Enum.map(
         records,
         &%{&1 | title: &1.title <> if(query.context.reading, do: " read", else: "")}
       )}
    end
  end

  test "named implementations work in native defaults, changes, and fragments" do
    source = """
    spark 1
    alias Elixir.Ash.Resource.Change.Builtins, as: Change
    alias Ash.Resource.Preparation.Builtins, as: Prepare
    resource SparkExamples.RemoteCallbacks.Entry do
      storage embedded
      attributes do
        attribute :uuid, :uuid, default: implementation(generate_uuid)
        attribute :title, :string do
          default implementation(draft)
          update_default implementation(updated)
        end
        attribute :status, :string
      end
      actions do
        defaults [:read, create: []]
        read :marked do
          prepare Prepare.before_action(implementation(reading))
          prepare after_action(implementation(loaded))
        end
        update :publish do
          accept []
          change Ash.Resource.Change.Builtins.before_transaction(implementation(start_publish))
          change before_action(implementation(stamp))
          change Change.after_transaction(implementation(mark_transaction), prepend?: true)
        end
      end
      calculations do
        calculate :heading, :string, expr(fragment(implementation(uppercase), title))
        calculate :absolute, :integer, expr(fragment(implementation(absolute), -3))
      end
    end
    """

    modules =
      [{"remote_callbacks.spark", source}]
      |> Ash.SparkFile.compile!(
        bindings: %{
          "generate_uuid" => &Ash.UUID.generate/0,
          "draft" => &SparkExamples.RemoteCallbacks.Entry.Functions.draft/0,
          "updated" => &SparkExamples.RemoteCallbacks.Entry.Functions.updated/0,
          "reading" => &SparkExamples.RemoteCallbacks.Entry.Functions.reading/2,
          "loaded" => &SparkExamples.RemoteCallbacks.Entry.Functions.loaded/3,
          "start_publish" => &SparkExamples.RemoteCallbacks.Entry.Functions.begin/2,
          "stamp" => &SparkExamples.RemoteCallbacks.Entry.Functions.stamp/2,
          "mark_transaction" => &SparkExamples.RemoteCallbacks.Entry.Functions.mark_transaction/3,
          "uppercase" => &SparkExamples.RemoteCallbacks.Entry.Functions.uppercase/1,
          "absolute" => &:erlang.abs/1
        }
      )
      |> Code.compile_string("generated_remote_callbacks.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    resource = SparkExamples.RemoteCallbacks.Entry
    entry = Ash.create!(resource)
    assert is_binary(entry.uuid)
    assert {:ok, _} = Ash.Type.cast_input(:uuid, entry.uuid)
    refute Ash.create!(resource).uuid == entry.uuid
    assert entry.title == "Draft"
    assert Ash.calculate!(entry, :heading) == "DRAFT"
    assert Ash.calculate!(entry, :absolute) == 3

    assert %{status: "Ready and published!", title: "Updated"} =
             Ash.update!(entry, %{}, action: :publish)

    assert [%{title: "Draft read"}] =
             resource
             |> Ash.DataLayer.Simple.set_data([entry])
             |> Ash.Query.for_read(:marked)
             |> Ash.read!()
  end

  test "qualified built-in calls report unknown functions and wrong argument counts" do
    for {call, expected} <- [
          {"Ash.Resource.Validation.Builtins.present()", "expected 1 or 2 arguments"},
          {"Ash.Resource.Validation.Builtins.no_such_validation(:title)",
           "unknown Ash DSL built-in"}
        ] do
      source = """
      spark 1
      resource Example.Validation do
        storage embedded
        validations do
          validate #{call}
        end
      end
      """

      assert [%{line: 5, message: message}] =
               Ash.SparkFile.Diagnostics.check([{"qualified_validation.spark", source}])

      assert message =~ expected
    end
  end

  test "change and preparation hooks report the expected callback arity" do
    for {action, hook, arity} <- [
          {"create", "change before_action", 2},
          {"create", "change after_transaction", 3},
          {"read", "prepare Ash.Resource.Preparation.Builtins.after_action", 3}
        ] do
      source = """
      spark 1
      resource Example.Callback do
        storage embedded
        actions do
          #{action} :test do
            #{hook}(implementation(wrong_arity))
          end
        end
      end
      """

      assert [%{line: 6, message: message}] =
               Ash.SparkFile.Diagnostics.check([{"action_hook.spark", source}],
                 bindings: %{"wrong_arity" => &String.trim/1}
               )

      assert message =~ "#{hook} expects a remote function of arity #{arity}"
    end
  end

  test "update_change checks a named callback in its second argument" do
    source = """
    spark 1
    resource Example.ChangeCallback do
      storage embedded
      actions do
        create :write do
          change update_change(:title, implementation(normalize))
        end
      end
    end
    """

    assert [%{line: 6, message: message}] =
             Ash.SparkFile.Diagnostics.check([{"change_callback.spark", source}],
               bindings: %{"normalize" => &String.trim/2}
             )

    assert message =~ "update_change expects a remote function of arity 1"
  end

  defmodule ActionImplementations do
    def fetch(query, _data_layer_query, _context) do
      {:ok, [struct(query.resource, %{title: Ash.Query.get_argument(query, :title)})]}
    end

    def persist(changeset, _context), do: Ash.Changeset.apply_attributes(changeset)
    def remove(changeset, _context), do: {:ok, changeset.data}

    def greet(input, _context) do
      {:ok, "Hello " <> Ash.ActionInput.get_argument(input, :name)}
    end
  end

  defmodule ConfiguredManualRead do
    use Ash.Resource.ManualRead

    @impl true
    def read(query, _data_layer_query, opts, _context) do
      {:ok, [struct(query.resource, %{title: Keyword.fetch!(opts, :title)})]}
    end
  end

  defmodule AggregateStorage do
    @behaviour Ash.DataLayer
    use Spark.Dsl.Extension, sections: []

    defdelegate resource_to_query(resource, domain), to: Ash.DataLayer.Ets
    def can?(_resource, {:aggregate, :custom}), do: true
    def can?(resource, capability), do: Ash.DataLayer.Ets.can?(resource, capability)
  end

  defmodule JoinTitles do
    use Ash.Resource.Aggregate.CustomAggregate
  end

  test "registered custom aggregates pass schema-checked options to Ash" do
    resource = SparkExamples.RegisteredAggregate.Entry

    source = """
    spark 1
    resource SparkExamples.RegisteredAggregate.Entry do
      domain SparkExamples.RegisteredAggregate
      use_options do
        data_layer #{inspect(AggregateStorage)}
      end

      attributes do
        uuid_primary_key :id
        attribute :source_only, :string
      end

      relationships do
        has_many :children, SparkExamples.RegisteredAggregate.Child, destination_attribute: :parent_id
      end

      actions do
        defaults [:read]
        read :with_titles do
          prepare build(aggregate: {:query_titles, :custom, :children, [
            implementation: join_titles(" / ", select: expr(title)), type: :string
          ]})
        end
      end

      aggregates do
        custom :titles, :children, :string do
          implementation join_titles(", ", select: expr(title))
        end

        custom :inline_titles, :children, :string, implementation: join_titles(delimiter: " | ")

        custom :explicit_titles, :children, :string do
          implementation {implementation(explicit_join), delimiter: "."}
        end
      end
      calculations do
        calculate :inline_call, :string, expr(
          custom_aggregate(children, type: :string, implementation: join_titles("~", select: expr(title <> parent(source_only))))
        )
        calculate :list_call, :string, expr(
          custom_aggregate(children, [type: :string, implementation: join_titles("/")])
        )
      end
    end

    resource SparkExamples.RegisteredAggregate.Child do
      domain SparkExamples.RegisteredAggregate
      storage ets

      attributes do
        uuid_primary_key :id
        attribute :parent_id, :uuid
        attribute :title, :string
      end

      actions do defaults [:read] end
    end
    """

    opts = [
      behaviors: [
        custom_aggregate: [
          join_titles: [
            implementation: JoinTitles,
            arguments: [delimiter: [type: :string, required: true], select: [type: :any]]
          ]
        ]
      ],
      bindings: %{"explicit_join" => JoinTitles}
    ]

    modules =
      [{"registered_aggregate.spark", source}]
      |> Ash.SparkFile.compile!(opts)
      |> Code.compile_string("generated_registered_aggregate.ex")

    on_exit(fn ->
      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    for {name, delimiter} <- [titles: ", ", inline_titles: " | ", explicit_titles: "."] do
      assert %{kind: :custom, implementation: {JoinTitles, options}} =
               Ash.Resource.Info.aggregate(resource, name)

      assert options[:delimiter] == delimiter
    end

    invalid_expression =
      String.replace(source, "select: expr(title", "select: expr(missing_title")

    assert [query_expression, declared_expression, inline_expression] =
             Ash.SparkFile.Diagnostics.check(
               [{"registered_aggregate.spark", invalid_expression}],
               opts
             )

    for diagnostic <- [query_expression, declared_expression, inline_expression] do
      assert diagnostic.severity == :error
      assert diagnostic.message =~ "missing_title"
      line = invalid_expression |> String.split("\n") |> Enum.at(diagnostic.line - 1)

      assert binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column) ==
               "missing_title"
    end

    for {name, delimiter} <- [inline_call: "~", list_call: "/"] do
      assert %{calculation: {Ash.Resource.Calculation.Expression, options}} =
               Ash.Resource.Info.calculation(resource, name)

      assert %Ash.Query.Call{name: :custom_aggregate, args: [_, arguments]} = options[:expr]
      assert {JoinTitles, implementation_options} = arguments[:implementation]
      assert implementation_options[:delimiter] == delimiter
    end

    assert %{
             valid?: true,
             aggregates: %{query_titles: %{implementation: {JoinTitles, query_options}}}
           } =
             Ash.Query.for_read(resource, :with_titles)

    assert query_options[:delimiter] == " / "

    [prefix, _] = String.split(source, ~s|join_titles(" / ",|, parts: 2)

    candidates =
      Ash.SparkFile.Completion.items(
        prefix,
        [],
        opts[:bindings],
        fn -> [source] end,
        source,
        fn -> %{} end,
        opts[:behaviors]
      )

    assert Enum.any?(candidates, &(&1.label == "join_titles"))

    for {marker, expected, excluded} <- [
          {~s|join_titles("~", select: expr(|, "title", "source_only"},
          {~s|join_titles("~", select: expr(title <> parent(|, "source_only", "title"}
        ] do
      [before_expression, _] = String.split(source, marker, parts: 2)

      labels =
        Ash.SparkFile.Completion.items(
          before_expression <> marker,
          [],
          %{},
          fn -> [source] end,
          source,
          fn -> %{} end,
          opts[:behaviors]
        )
        |> Enum.map(& &1.label)

      assert expected in labels
      refute excluded in labels
    end

    invalid = String.replace(source, ~s|join_titles(", ",|, "join_titles(:wrong,")

    assert [%{line: line, column: first, end_column: last, message: message}] =
             Ash.SparkFile.Diagnostics.check([{"registered_aggregate.spark", invalid}], opts)

    assert message =~ "invalid custom aggregate 'join_titles'"

    assert binary_part(Enum.at(String.split(invalid, "\n"), line - 1), first, last - first) ==
             ":wrong"

    invalid_inline = String.replace(source, ~s|join_titles("~",|, "join_titles(:wrong,")

    assert [%{line: line, column: first, end_column: last, message: message}] =
             Ash.SparkFile.Diagnostics.check(
               [{"registered_aggregate.spark", invalid_inline}],
               opts
             )

    assert message =~ "invalid custom aggregate 'join_titles'"

    assert binary_part(Enum.at(String.split(invalid_inline, "\n"), line - 1), first, last - first) ==
             ":wrong"

    invalid_query =
      String.replace(source, ~s|join_titles(" / ", select: expr(title))|, "missing_join()")

    assert [%{line: line, column: first, end_column: last, message: message}] =
             Ash.SparkFile.Diagnostics.check(
               [{"invalid_query_aggregate.spark", invalid_query}],
               opts
             )

    assert message == "unknown custom aggregate 'missing_join'"

    assert binary_part(Enum.at(String.split(invalid_query, "\n"), line - 1), first, last - first) ==
             "missing_join"

    invalid = String.replace(source, ~s|join_titles("/")|, "unknown_join(:wrong)")

    {expression, line} =
      invalid
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.find(fn {text, _line} -> String.contains?(text, "unknown_join") end)

    {column, length} = :binary.match(expression, "unknown_join")

    assert [%{line: ^line, column: ^column, end_column: end_column, message: message}] =
             Ash.SparkFile.Diagnostics.check([{"registered_aggregate.spark", invalid}], opts)

    assert end_column == column + length
    assert message == "unknown custom aggregate 'unknown_join'"
  end

  defmodule ConfiguredManualWrites do
    use Ash.Resource.ManualCreate
    use Ash.Resource.ManualUpdate
    use Ash.Resource.ManualDestroy

    @impl Ash.Resource.ManualCreate
    def create(changeset, opts, _context), do: write_title(changeset, opts)

    @impl Ash.Resource.ManualUpdate
    def update(changeset, opts, _context), do: write_title(changeset, opts)

    @impl Ash.Resource.ManualDestroy
    def destroy(changeset, opts, _context),
      do: {:ok, %{changeset.data | title: Keyword.fetch!(opts, :title)}}

    defp write_title(changeset, opts) do
      changeset
      |> Ash.Changeset.force_change_attribute(:title, Keyword.fetch!(opts, :title))
      |> Ash.Changeset.apply_attributes()
    end
  end

  test "registered manual calls bind options using the action's native behavior" do
    source = """
    spark 1
    resource SparkExamples.RegisteredManual.Entry do
      domain SparkExamples.RegisteredManual
      storage ets
      ets do private? true end

      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end

      actions do
        defaults [:read]

        read :fetch do
          manual configured("Fetched")
        end

        create :record, manual: configured("Created")

        update :rename do
          manual configured(title: "Renamed")
        end

        destroy :remove do
          manual configured("Removed")
        end
      end
    end
    """

    registrations =
      for {kind, implementation} <- [
            manual_read: ConfiguredManualRead,
            manual_create: ConfiguredManualWrites,
            manual_update: ConfiguredManualWrites,
            manual_destroy: ConfiguredManualWrites
          ] do
        {kind,
         [
           configured: [
             implementation: implementation,
             arguments: [title: [type: :string, required: true]]
           ]
         ]}
      end

    modules =
      [{"registered_manual.spark", source}]
      |> Ash.SparkFile.compile!(behaviors: registrations)
      |> Code.compile_string("generated_registered_manual.ex")

    on_exit(fn ->
      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    resource = SparkExamples.RegisteredManual.Entry
    assert [%{title: "Fetched"}] = Ash.read!(resource, action: :fetch)
    assert %{title: "Created"} = created = Ash.create!(resource, %{}, action: :record)
    assert %{title: "Renamed"} = renamed = Ash.update!(created, %{}, action: :rename)
    assert %{title: "Removed"} = Ash.destroy!(renamed, action: :remove, return_destroyed?: true)

    missing = Keyword.delete(registrations, :manual_read)

    assert [%{message: "unknown manual read 'configured'"}] =
             Ash.SparkFile.Diagnostics.check([{"registered_manual.spark", source}],
               behaviors: missing
             )

    invalid = String.replace(source, ~s|configured("Fetched")|, "configured(:wrong)")

    assert [%{line: 16, column: 24, end_column: 30, message: message}] =
             Ash.SparkFile.Diagnostics.check([{"registered_manual.spark", invalid}],
               behaviors: registrations
             )

    assert message =~ "invalid manual read 'configured'"
  end

  test "named implementations run manual CRUD and generic actions through Ash" do
    source = """
    spark 1
    resource SparkExamples.NamedActions.Entry do
      domain SparkExamples.NamedActions
      storage ets
      ets do private? true end
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end

      actions do
        defaults [:read]

        read :fetch do
          argument :title, :string, allow_nil?: false
          manual implementation(fetch)
        end

        read :preset do
          manual {implementation(preset), title: "Configured"}
        end

        create :record do
          accept [:title]
          manual implementation(persist)
        end

        update :rename do
          accept [:title]
          manual implementation(persist)
        end

        destroy :remove do
          manual implementation(remove)
        end

        action :greet, :string do
          argument :name, :string, allow_nil?: false
          run implementation(greet)
        end
      end
    end
    """

    modules =
      [{"named_actions.spark", source}]
      |> Ash.SparkFile.compile!(
        bindings: %{
          "fetch" => &ActionImplementations.fetch/3,
          "preset" => ConfiguredManualRead,
          "persist" => &ActionImplementations.persist/2,
          "remove" => &ActionImplementations.remove/2,
          "greet" => &ActionImplementations.greet/2
        }
      )
      |> Code.compile_string("generated_named_actions.ex")

    on_exit(fn ->
      for {module, _} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    resource = SparkExamples.NamedActions.Entry

    record = Ash.create!(resource, %{title: "Original"}, action: :record)
    assert %{title: "Original"} = record

    assert [%{title: "Fetched"}] =
             resource |> Ash.Query.for_read(:fetch, %{title: "Fetched"}) |> Ash.read!()

    assert [%{title: "Configured"}] = resource |> Ash.Query.for_read(:preset) |> Ash.read!()

    updated = Ash.update!(record, %{title: "Updated"}, action: :rename)
    assert %{title: "Updated"} = updated
    assert :ok = Ash.destroy!(updated, action: :remove)

    assert "Hello Ash" =
             resource |> Ash.ActionInput.for_action(:greet, %{name: "Ash"}) |> Ash.run_action!()
  end

  test "unsupported capture syntax reports the position of the reference" do
    for reference <- ["&Ash.UUID.generate/0", "&local/0", "&(&1 + 1)"] do
      source = """
      spark 1
      resource Example.Callback do
        storage embedded
        attributes do
          attribute :id, :uuid, default: #{reference}
        end
      end
      """

      assert [%{line: 5, column: 35, message: message}] =
               Ash.SparkFile.Diagnostics.check([{"capture.spark", source}])

      assert message =~ "reference a named host function with implementation(name)"
    end
  end

  test "static module attributes can be reused by Ash declarations and expressions" do
    source = """
    spark 1
    resource SparkExamples.StaticValues.Entry do
      @max_length 8
      @title_constraints [max_length: @max_length]
      @fields [:title]
      @start_title "Draft"
      @title_field :title
      @lookup_key "lookup"
      @context_path [:search, 42]
      @pattern "^[a-z]+$"
      @regex_options "i"
      @milliseconds 2000
      storage embedded

      attributes do
        attribute :title, :string, default: @start_title, constraints: @title_constraints
      end

      actions do
        defaults [:read, create: @fields]

        read :matching_input do
          argument :lookup, :string
          filter expr(^ref(@title_field) == ^arg(@lookup_key))
        end

        read :matching_context do
          filter expr(^ref(@title_field) == ^context(@context_path))
        end

        create :validated do
          accept @fields
          validate match(:title, regex(@pattern, @regex_options))
        end
      end

      calculations do
        calculate :delay, :integer, expr(^@milliseconds)
        calculate :remaining, :integer, expr(@max_length - string_length(title))
        calculate :label, :string, expr(if(title == ^@start_title, "first", else: "edited"))
      end

      @start_title "Revision"
      attributes do
        attribute :subtitle, :string, default: @start_title
      end
    end
    """

    modules =
      [{"static_values.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_static_values.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    resource = SparkExamples.StaticValues.Entry
    entry = Ash.create!(resource)
    assert entry.title == "Draft"
    assert entry.subtitle == "Revision"
    assert Ash.calculate!(entry, :remaining) == 3
    assert Ash.calculate!(entry, :label) == "first"
    assert Ash.calculate!(entry, :delay) == 2000

    query = Ash.DataLayer.Simple.set_data(resource, [entry, %{entry | title: "Other"}])

    assert [%{title: "Draft"}] =
             query |> Ash.Query.for_read(:matching_input, %{lookup: "Draft"}) |> Ash.read!()

    assert [%{title: "Draft"}] =
             query
             |> Ash.Query.set_context(%{search: %{42 => "Draft"}})
             |> Ash.Query.for_read(:matching_context)
             |> Ash.read!()

    assert {:ok, %{title: "VALID"}} = Ash.create(resource, %{title: "VALID"}, action: :validated)

    assert {:error, %Ash.Error.Invalid{}} =
             Ash.create(resource, %{title: "42"}, action: :validated)

    assert {:ok, %{title: "Updated"}} = Ash.create(resource, %{title: "Updated"})
    assert {:error, %Ash.Error.Invalid{}} = Ash.create(resource, %{title: "A longer title"})
  end

  test "module aliases follow source order through declarations, defaults, and expressions" do
    source = """
    spark 1
    alias SparkExamples.Aliases, as: Demo

    resource Demo.Record do
      domain Demo
      alias Demo.{Related, Identifier}
      alias Elixir.Ash.Expr, as: E
      alias URI, as: Ash
        @id_type Identifier
      alias Demo.Related, as: Identifier
      storage ets
      ets do private? true end

      attributes do
        uuid_primary_key :id
        attribute :slug, @id_type, default: "draft"
        attribute :generated, :uuid, default: implementation(generate_uuid)
        attribute :description, :string, default: "Identifier"
      end

      actions do
        defaults [:read, create: []]
        read :by_slug do
          argument :value, :string, allow_nil?: false
          filter E.expr do
            slug == ^E.arg(:value)
          end
        end
      end

      relationships do
        has_many :related, Related
      end

      calculations do
        calculate :has_related, :boolean, E.expr do: exists(Related, true)
        calculate :slug_size, :integer, E.expr string_length(slug)
        calculate :display_title, :string, expr(
          Elixir.Ash.Expr.expr do
            string_downcase("TITLE: " <> slug)
          end
        )
        calculate :rank, :decimal, expr(^decimal("1.25") + ^decimal("0"))
        calculate :pinned_values, :term, expr(^[
          range(:empty),
          decimal("1.25")
        ])
        calculate :related_names, {:array, :string},
          {Elixir.Ash.SparkFile.DeclarationsTest.LoadedTitles, relationship: :related,
           query: implementation(shown_related)}
      end

      alias Ash, as: Demo
    end

    resource Demo.Related do
      domain Demo
      storage ets
      ets do private? true end

      attributes do
        uuid_primary_key :id
        attribute :title, :string, public?: true
      end

      actions do
        defaults [:read, create: [:title, :record_id]]
      end

      relationships do
        belongs_to :record, Demo.Record
      end
    end

    new_type Demo.Identifier do
      subtype_of :string
      constraints [min_length: 3]
    end
    """

    modules =
      [{"aliases.spark", source}]
      |> Ash.SparkFile.compile!(
        bindings: %{
          "generate_uuid" => &Ash.UUID.generate/0,
          "shown_related" => &ReadQueryFixtures.shown_related/0
        }
      )
      |> Code.compile_string("generated_aliases.ex")

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(SparkExamples.Aliases.Record)
      Ash.DataLayer.Ets.stop(SparkExamples.Aliases.Related)

      Enum.each(modules, fn {module, _} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    resource = SparkExamples.Aliases.Record
    target = SparkExamples.Aliases.Related

    assert Ash.Resource.Info.attribute(resource, :slug).type == SparkExamples.Aliases.Identifier
    assert Ash.Resource.Info.relationship(resource, :related).destination == target

    record = Ash.create!(resource)
    assert record.slug == "draft"
    assert record.description == "Identifier"
    assert is_binary(record.generated)

    assert [%{id: id}] =
             resource |> Ash.Query.for_read(:by_slug, %{value: "draft"}) |> Ash.read!()

    assert id == record.id
    assert Ash.calculate!(record, :display_title) == "title: draft"
    assert Decimal.equal?(Ash.calculate!(record, :rank), Decimal.new("1.25"))
    assert Ash.calculate!(record, :pinned_values) == [Ash.Range.empty(), Decimal.new("1.25")]

    Ash.create!(target, %{title: "Shown", record_id: record.id})
    Ash.create!(target, %{title: "Hidden", record_id: record.id})

    assert %{has_related: true, slug_size: 5, related_names: ["Shown"]} =
             Ash.get!(resource, record.id, load: [:has_related, :slug_size, :related_names])
  end

  test "alias declarations diagnose an invalid alias name at the Spark source" do
    source = """
    spark 1
    resource Example.Aliases do
      alias Ash.UUID, as: :short
      storage embedded
    end
    """

    assert [%{line: 3, column: 2, message: "expected alias Module or alias Module, as: Name"}] =
             Ash.SparkFile.Diagnostics.check([{"bad_alias.spark", source}])
  end

  test "module attributes diagnose missing values and reject function calls" do
    source = """
    spark 1
    resource Example.Outside do
      @label "Outside"
      storage embedded
    end

    resource Example.Inside do
      storage embedded
      attributes do
        attribute :title, :string, default: @label
      end
    end
    """

    assert [%{line: 10, column: 40, message: "undefined module attribute @label"}] =
             Ash.SparkFile.Diagnostics.check([{"unknown_static_value.spark", source}])

    impure = """
    spark 1
    resource Example.Volatile do
      @value DateTime.utc_now()
      storage embedded
    end
    """

    assert [%{line: 3, column: 2, message: "module attribute @value requires a static value"}] =
             Ash.SparkFile.Diagnostics.check([{"invalid_static_value.spark", impure}])
  end

  test "an unbound implementation reports its Spark source" do
    source = """
    spark 1
    resource Post do
      domain Blog
      dsl do
        actions do
          create :publish do change implementation(stamp) end
        end
      end
    end
    """

    error =
      assert_raise CompileError, ~r/no implementation bound for 'stamp'/, fn ->
        Ash.SparkFile.compile!([{"bindings.spark", source}])
      end

    assert error.file == "bindings.spark"
    assert error.line == 6
  end

  test "a closure bound as an implementation reports its Spark source" do
    source = """
    spark 1
    resource Post do
      domain Blog
      attributes do
        attribute :title, :string, default: implementation(title)
      end
    end
    """

    bindings = %{"title" => fn -> "Spark" end}

    error =
      assert_raise CompileError, ~r/implementation 'title' cannot be emitted/, fn ->
        Ash.SparkFile.compile!([{"bindings.spark", source}], bindings: bindings)
      end

    assert error.file == "bindings.spark"
    assert error.line == 5
  end
end
