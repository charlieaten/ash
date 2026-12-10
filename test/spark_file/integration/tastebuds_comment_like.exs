# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

require Ash.Expr
import ExUnit.Assertions
import Ash.Signals.Test, only: [assert_emits_signal: 4]

[tastebuds_dir, socket_dir] = System.argv()

local_adapters? = System.get_env("SPARK_PARITY_LOCAL_ADAPTERS") == "1"

if !local_adapters? do
  tastebuds_build =
    System.get_env("TASTEBUDS_BUILD_PATH", Path.join(tastebuds_dir, "_build/test"))

  # Ecto SQL uses Ecto's query structs. Load both from the same build before
  # starting either application so the adapter sees the matching struct shape.
  for app <- ~w(ash_postgres ash_sql ecto ecto_sql postgrex db_connection) do
    path = Path.join([tastebuds_build, "lib", app, "ebin"])

    if !Code.prepend_path(path) do
      raise "Missing Tastebuds dependency build at #{path}"
    end
  end
end

defmodule SparkExamples.ParityRepo do
  use AshPostgres.Repo, otp_app: :ash, warn_on_missing_ash_functions?: false

  def min_pg_version, do: %Version{major: 16, minor: 0, patch: 0}
end

defmodule SparkExamples.JoinMembershipLabels do
  use Ash.Resource.Aggregate.CustomAggregate
  use AshPostgres.CustomAggregate

  require Ecto.Query

  @impl AshPostgres.CustomAggregate
  def dynamic(opts, binding) do
    delimiter = Keyword.fetch!(opts, :delimiter)
    column = Ash.Query.Ref.name(Keyword.get(opts, :select, %Ash.Query.Ref{attribute: :label}))

    Ecto.Query.dynamic(
      [],
      fragment(
        "string_agg(?, ? order by ?)",
        field(as(^binding), ^column),
        ^delimiter,
        field(as(^binding), ^column)
      )
    )
  end
end

defmodule SparkExamples.NativeAggregateParity do
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource SparkExamples.NativeAggregateParity.Group
  end
end

defmodule SparkExamples.NativeAggregateParity.Group do
  use Ash.Resource,
    domain: SparkExamples.NativeAggregateParity,
    data_layer: AshPostgres.DataLayer

  require Ash.Expr

  postgres do
    table "parity_group"
    repo(SparkExamples.ParityRepo)
  end

  attributes do
    uuid_primary_key :id
  end

  relationships do
    has_many :memberships, SparkExamples.Groups.Membership do
      destination_attribute :group_id
    end
  end

  code_interface do
    define :with_default_labels do
      action :read

      default_options query: [
                        aggregate:
                          {:default_labels, :custom, :memberships,
                           [
                             type: :string,
                             query: [filter: Ash.Expr.expr(contains(label, "Ant"))],
                             implementation:
                               {SparkExamples.JoinMembershipLabels,
                                delimiter: " + ", select: Ash.Expr.expr(label)}
                           ]}
                      ]
    end
  end

  actions do
    defaults [:read]

    read :with_labels do
      prepare build(
                aggregate:
                  {:prepared_labels, :custom, :memberships,
                   [
                     type: :string,
                     implementation: {SparkExamples.JoinMembershipLabels, delimiter: " / "}
                   ]}
              )
    end

    read :matching_labels do
      filter memberships: [label: [ilike: "a%"]]
    end
  end

  aggregates do
    custom :joined_labels, :memberships, :string do
      implementation {SparkExamples.JoinMembershipLabels, delimiter: ", "}
    end
  end

  calculations do
    calculate :calculated_labels,
              :string,
              expr(
                custom_aggregate(memberships,
                  type: :string,
                  implementation:
                    ^{SparkExamples.JoinMembershipLabels, delimiter: " | ", select: expr(status)}
                )
              )
  end
end

alias SparkExamples.ParityRepo
alias SparkExamples.Accounts.User
alias SparkExamples.Groups.{Bite, Group, Membership}
alias SparkExamples.Reviews.{Comment, CommentLike, NativeCommentLike, Signals}

Application.put_env(:ash, ParityRepo,
  socket_dir: socket_dir,
  port: 5432,
  database: "postgres",
  username: "spark_parity",
  pool_size: 1,
  log: false
)

assert {:ok, _} = Application.ensure_all_started(:ash)
assert {:ok, _} = Application.ensure_all_started(:ecto_sql)
assert {:ok, _} = Application.ensure_all_started(:postgrex)
assert {:ok, _} = ParityRepo.start_link()

for statement <- [
      "create table parity_user (id uuid primary key)",
      "create table parity_group (id uuid primary key)",
      "create table parity_membership (id uuid primary key, status text, label text, user_id uuid, group_id uuid)",
      "create table parity_bite (id uuid primary key, group_id uuid)",
      "create table parity_comment (id uuid primary key, bite_id uuid)",
      """
      create table comment_likes (
        user_id uuid references parity_user (id) on delete cascade,
        comment_id uuid references parity_comment (id) on delete cascade,
        inserted_at timestamp(6),
        updated_at timestamp(6),
        primary key(user_id, comment_id)
      )
      """,
      "create table native_comment_likes (like comment_likes including all)",
      "alter table native_comment_likes add foreign key (user_id) references parity_user (id) on delete cascade",
      "alter table native_comment_likes add foreign key (comment_id) references parity_comment (id) on delete cascade"
    ] do
  Ecto.Adapters.SQL.query!(ParityRepo, statement, [])
end

support =
  Path.join(__DIR__, "../fixtures/comment_like_support.spark")
  |> File.read!()
  |> String.replace("mnesia do table :spark_comment_like_users end", "storage mnesia")
  |> then(fn source ->
    Regex.replace(~r/(resource (\S+) do\n    domain \S+\n)    storage mnesia/, source, fn _,
                                                                                          head,
                                                                                          module ->
      table = "parity_" <> (module |> String.split(".") |> List.last() |> Macro.underscore())

      head <>
        "    postgres do\n        table \"#{table}\"\n        repo SparkExamples.ParityRepo\n    end"
    end)
  end)

native_path = Path.join(tastebuds_dir, "lib/tastebuds/reviews/comment/like.ex")

native =
  native_path
  |> File.read!()
  |> String.replace("Tastebuds.Reviews.Comment.Like", "SparkExamples.Reviews.NativeCommentLike")
  |> String.replace("Tastebuds.Repo", "SparkExamples.ParityRepo")
  |> String.replace("Tastebuds.", "SparkExamples.")
  |> String.replace(~s|table "comment_likes"|, ~s|table "native_comment_likes"|)

spark_path = Path.join(__DIR__, "tastebuds_comment_like.spark")
spark = File.read!(spark_path)

spark_aggregate = """
spark 1
resource SparkExamples.SparkAggregateParity.Group do
  domain SparkExamples.SparkAggregateParity

  postgres do
    table "parity_group"
    repo SparkExamples.ParityRepo
  end

  attributes do
    uuid_primary_key :id
  end

  relationships do
    has_many :memberships, SparkExamples.Groups.Membership, destination_attribute: :group_id
  end

  code_interface do
    define :with_default_labels do
      action :read
      default_options [query: [aggregate: {:default_labels, :custom, :memberships, [
        type: :string,
        query: [filter: expr(contains(label, "Ant"))],
        implementation: join_membership_labels(" + ", select: expr(label))
      ]}]]
    end
  end

  actions do
    defaults [:read]

    read :with_labels do
      prepare build(aggregate: {:prepared_labels, :custom, :memberships, [
        type: :string,
        implementation: join_membership_labels(" / ")
      ]})
    end
    read :matching_labels do
      filter [memberships: [label: [ilike: "a%"]]]
    end
  end

  aggregates do
    custom :joined_labels, :memberships, :string do
      implementation join_membership_labels(", ")
    end
  end

  calculations do
    calculate :calculated_labels, :string, expr(
      custom_aggregate(memberships, type: :string, implementation: join_membership_labels(" | ", select: expr(status)))
    )
  end
end
"""

behaviors = [
  custom_aggregate: [
    join_membership_labels: [
      implementation: SparkExamples.JoinMembershipLabels,
      arguments: [delimiter: [type: :string, required: true], select: [type: :any]]
    ]
  ]
]

Application.put_env(:ash, :spark_file_extensions, resource: [AshPostgres.DataLayer])
extensions = Mix.Tasks.Ash.Spark.Generate.compiler_options()[:extensions]

assert_raise CompileError, ~r/unknown resource section 'postgres'/, fn ->
  Ash.SparkFile.compile!([{spark_path, spark}])
end

generated =
  Ash.SparkFile.compile!(
    [
      {spark_path, spark},
      {"comment_like_support.spark", support},
      {"custom_aggregate_parity.spark", spark_aggregate}
    ],
    behaviors: behaviors,
    extensions: extensions
  )

Code.compile_string(generated <> "\n" <> native, "tastebuds_comment_like_parity.ex")

[before_reference, _] = String.split(spark, "reference :user", parts: 2)

labels = fn suffix ->
  (before_reference <> suffix)
  |> Ash.SparkFile.Completion.items(extensions, %{}, fn -> [spark, support] end, spark)
  |> Enum.map(& &1.label)
end

assert labels.("reference ") == [":comment", ":user"]
assert ":delete" in labels.("reference :user, on_delete: ")

create = fn resource, values ->
  Ash.create!(resource, values, action: :create, authorize?: false)
end

group = create.(Group, %{})
bite = create.(Bite, %{group_id: group.id})
private = create.(Comment, %{bite_id: bite.id})
private_id = private.id
public = create.(Comment, %{})
member = create.(User, %{})
other = create.(User, %{})
outsider = create.(User, %{})
membership = create.(Membership, %{user_id: member.id, group_id: group.id, status: :active})
create.(Membership, %{user_id: other.id, group_id: group.id, status: :active})

likes =
  for {resource, table} <- [
        {CommentLike, "comment_likes"},
        {NativeCommentLike, "native_comment_likes"}
      ] do
    assert Ash.DataLayer.data_layer(resource) == AshPostgres.DataLayer
    assert AshPostgres.DataLayer.Info.table(resource) == table
    assert Ash.Resource.Info.primary_key(resource) == [:user_id, :comment_id]
    assert %{on_delete: :delete} = AshPostgres.DataLayer.Info.reference(resource, :user)
    assert %{on_delete: :delete} = AshPostgres.DataLayer.Info.reference(resource, :comment)

    assert %{accept: [:comment_id], emits: [%{signal_module: Signals, signal: :comment_liked}]} =
             Ash.Resource.Info.action(resource, :create)

    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.create(resource, %{comment_id: private_id}, actor: outsider, authorize?: true)

    assert {:ok, liked} =
             assert_emits_signal(
               Signals,
               :comment_liked,
               %{comment_id: ^private_id, inserted_at: emitted_at},
               fn ->
                 Ash.create(resource, %{comment_id: private_id}, actor: member, authorize?: true)
               end
             )

    assert liked.user_id == member.id
    assert liked.inserted_at == emitted_at

    loaded = Ash.load!(liked, [:user, :comment], authorize?: false)
    assert loaded.user.id == member.id
    assert loaded.comment.id == private_id

    assert {:error, %Ash.Error.Invalid{}} =
             Ash.create(resource, %{comment_id: private_id}, actor: member, authorize?: true)

    assert {:ok, public_like} =
             Ash.create(resource, %{comment_id: public.id}, actor: outsider, authorize?: true)

    visible_ids = fn actor ->
      resource
      |> Ash.read!(actor: actor, authorize?: true)
      |> Enum.map(& &1.comment_id)
      |> Enum.sort()
    end

    assert visible_ids.(member) == Enum.sort([public.id, private_id])
    assert visible_ids.(outsider) == [public.id]
    assert {:error, %Ash.Error.Forbidden{}} = Ash.destroy(liked, actor: other, authorize?: true)

    {liked, public_like}
  end

Ash.destroy!(membership, authorize?: false)

for {liked, public_like} <- likes do
  assert {:error, %Ash.Error.Forbidden{}} = Ash.destroy(liked, actor: member, authorize?: true)
  assert :ok = Ash.destroy(public_like, actor: outsider, authorize?: true)
end

create.(Membership, %{user_id: member.id, group_id: group.id, status: :active})
for {liked, _} <- likes, do: assert(:ok = Ash.destroy(liked, actor: member, authorize?: true))

for resource <- [CommentLike, NativeCommentLike] do
  assert {:ok, _} =
           Ash.create(resource, %{comment_id: public.id}, actor: outsider, authorize?: true)
end

Ecto.Adapters.SQL.query!(ParityRepo, "delete from parity_comment where id::text = $1", [public.id])

for resource <- [CommentLike, NativeCommentLike] do
  assert [] = Ash.read!(resource, authorize?: false)
end

IO.puts(
  "Spark and native Tastebuds Comment Like agree on PostgreSQL metadata, authorization, relationship loads, destroys, cascades, and emitted signal values."
)

catalog = Ash.SparkFile.Completion.Compiled.expression_catalog([{Membership, nil}])
[filter_prefix, _] = String.split(spark_aggregate, "ilike: ", parts: 2)

assert %{label: "ilike", insertText: "ilike: "} in Enum.map(
         Ash.SparkFile.Completion.items(
           filter_prefix,
           extensions,
           %{},
           fn -> [spark_aggregate] end,
           spark_aggregate,
           fn ->
             %{expression_functions: catalog}
           end
         ),
         &Map.take(&1, [:label, :insertText])
       )

empty_group = create.(Group, %{})
create.(Membership, %{user_id: member.id, group_id: group.id, status: :active, label: "Zebra"})
create.(Membership, %{user_id: member.id, group_id: group.id, status: :active, label: "Ant"})

for resource <- [
      SparkExamples.NativeAggregateParity.Group,
      SparkExamples.SparkAggregateParity.Group
    ] do
  assert Enum.map(Ash.read!(resource, action: :matching_labels, authorize?: false), & &1.id) == [
           group.id
         ]

  rows =
    resource
    |> Ash.Query.load([:joined_labels, :calculated_labels])
    |> Ash.read!(action: :with_labels, authorize?: false)
    |> Map.new(fn row ->
      {row.id, {row.joined_labels, row.calculated_labels, row.aggregates[:prepared_labels]}}
    end)

  assert rows == %{
           group.id => {"Ant, Zebra", "active | active | active | active", "Ant / Zebra"},
           empty_group.id => {nil, nil, nil}
         }

  assert {:ok, defaults} = apply(resource, :with_default_labels, [[authorize?: false]])

  assert Map.new(defaults, &{&1.id, &1.aggregates[:default_labels]}) == %{
           group.id => "Ant",
           empty_group.id => nil
         }
end

IO.puts(
  "Spark and native Ash agree on declared, expression, prepared, and interface default custom aggregate results on PostgreSQL."
)

group_resource = SparkExamples.ThroughPostgres.Group
link_resource = SparkExamples.ThroughPostgres.Link
tag_resource = SparkExamples.ThroughPostgres.Tag
through_source = Path.join(__DIR__, "through_ancestors.spark")

assert [] =
         Ash.SparkFile.Diagnostics.check([{through_source, File.read!(through_source)}],
           extensions: extensions
         )

Ecto.Adapters.SQL.query!(
  ParityRepo,
  "create table parity_ancestor_group (id uuid primary key, minimum integer, parent_id uuid)",
  []
)

Ecto.Adapters.SQL.query!(
  ParityRepo,
  "create table parity_ancestor_link (id uuid primary key, group_id uuid, tag_id uuid, rank integer)",
  []
)

Ecto.Adapters.SQL.query!(
  ParityRepo,
  "create table parity_ancestor_tag (id uuid primary key, score integer, owner_id uuid)",
  []
)

owner = Ash.create!(group_resource, %{minimum: 1})
outer = Ash.create!(group_resource, %{minimum: 100})
low = Ash.create!(group_resource, %{minimum: 2, parent_id: outer.id})
high = Ash.create!(group_resource, %{minimum: 3, parent_id: outer.id})
shared_tag = Ash.create!(tag_resource, %{score: 25, owner_id: owner.id})
excluded_tag = Ash.create!(tag_resource, %{score: 29, owner_id: high.id})
owner_id = owner.id
shared_tag_id = shared_tag.id

for {subgroup, tag} <- [{low, shared_tag}, {high, shared_tag}, {high, excluded_tag}] do
  Ash.create!(link_resource, %{group_id: subgroup.id, tag_id: tag.id, rank: 4})
end

assert [%{nested_qualifying_tags: [%{id: ^shared_tag_id}]}, %{nested_qualifying_tags: []}] =
         Ash.load!([low, high], :nested_qualifying_tags, authorize?: true)

assert %{nested_limited_qualifying_tags: []} =
         Ash.load!(low, :nested_limited_qualifying_tags, authorize?: true)

assert %{raised_limit_tags: [%{id: ^shared_tag_id}]} =
         Ash.load!(low, :raised_limit_tags, authorize?: true)

assert %{widened_links: [%{tag_id: ^shared_tag_id}]} =
         Ash.load!(low, :widened_links, authorize?: true)

assert %{highest_scoring_tags: [%{id: ^shared_tag_id}]} =
         Ash.load!(low, :highest_scoring_tags, authorize?: true)

through_relationship_ancestor_filters? =
  Ash.DataLayer.data_layer_can?(group_resource, :through_relationship_ancestor_filters)

if local_adapters? do
  assert through_relationship_ancestor_filters?,
         "The local AshPostgres build must support through relationship ancestor filters"
end

if through_relationship_ancestor_filters? do
  assert %{
           subgroup_strict_tag_owners: [%{id: ^owner_id}],
           subgroup_qualifying_tag_owners: [%{id: ^owner_id}],
           strict_subgroup_tag_owners: [%{id: ^owner_id}]
         } =
           Ash.load!(
             outer,
             [
               :subgroup_strict_tag_owners,
               :subgroup_qualifying_tag_owners,
               :strict_subgroup_tag_owners
             ],
             authorize?: true
           )

  assert %{subgroup_qualifying_tag_owners: []} =
           Ash.load!(outer, :subgroup_qualifying_tag_owners,
             authorize?: true,
             actor: %{maximum_score: 24}
           )

  IO.puts("PostgreSQL used the original ancestor for nested through and many-to-many filters.")
else
  assert {:error, error} = Ash.load(outer, :subgroup_strict_tag_owners, authorize?: true)
  assert Exception.message(error) =~ "Cannot bind parent/1 in nested through filter"
  IO.puts("The installed AshPostgres adapter reports unsupported intermediate ancestor bindings.")
end

if Ash.DataLayer.data_layer_can?(group_resource, :through_relationship_windows) do
  # The same tag can be reached twice. The offset counts the selected tags,
  # so it must advance to the next tag after the shared one.
  second_tag = Ash.create!(tag_resource, %{score: 15, owner_id: high.id})
  hidden_tag = Ash.create!(tag_resource, %{score: 80, owner_id: outer.id})

  for tag <- [shared_tag, second_tag, hidden_tag] do
    Ash.create!(link_resource, %{group_id: low.id, tag_id: tag.id, rank: 3})
  end

  high_id = high.id
  high_tag_id = excluded_tag.id

  assert [
           %{
             highest_scoring_tags_alias: [%{id: ^shared_tag_id}],
             owners_of_highest_scoring_tags: [%{id: ^owner_id}],
             owners_of_second_highest_tags: [%{id: ^high_id}]
           },
           %{
             highest_scoring_tags_alias: [%{id: ^high_tag_id}],
             owners_of_highest_scoring_tags: [%{id: ^high_id}],
             owners_of_second_highest_tags: [%{id: ^owner_id}]
           }
         ] =
           Ash.load!(
             [low, high],
             [
               :highest_scoring_tags_alias,
               :owners_of_highest_scoring_tags,
               :owners_of_second_highest_tags
             ],
             authorize?: true
           )

  second_tag_id = second_tag.id

  assert %{limited_runner_up_tags_alias: [%{id: ^second_tag_id}]} =
           Ash.load!(low, :limited_runner_up_tags_alias, authorize?: true)

  loaded = Ash.load!(outer, :subgroup_top_tag_owners, authorize?: true)

  assert Enum.sort(Enum.map(loaded.subgroup_top_tag_owners, & &1.id)) ==
           Enum.sort([owner_id, high_id])

  IO.puts("PostgreSQL retained the sorted, distinct selection for each bounded through path.")

  if Ash.DataLayer.data_layer_can?(group_resource, :exists_through_relationship_windows) do
    low_id = low.id
    outer_id = outer.id

    for {action, argument, selected, outside, expected_id} <- [
          {:with_selected_score, :score, 25, 15, low_id},
          {:with_selected_owner, :owner_minimum, 1, 3, low_id},
          {:with_selected_subgroup_score, :score, 25, 15, outer_id}
        ] do
      assert [%{id: ^expected_id}] =
               group_resource
               |> Ash.Query.for_read(action, %{argument => selected})
               |> Ash.read!(authorize?: false)

      assert [] ==
               group_resource
               |> Ash.Query.for_read(action, %{argument => outside})
               |> Ash.read!(authorize?: false)
    end

    IO.puts("PostgreSQL evaluated Spark exists filters against the bounded through selection.")
  end

  if Ash.DataLayer.data_layer_can?(
       group_resource,
       :authorized_exists_through_relationship_windows
     ) do
    low_id = low.id
    outer_id = outer.id

    input_matches = fn score, options ->
      group_resource
      |> Ash.Query.filter_input(id: low_id)
      |> Ash.Query.filter_input(
        Ash.Expr.expr(exists(highest_scoring_tags_alias, score == ^score))
      )
      |> Ash.read!(options)
    end

    for {score, expected} <- [{25, [low_id]}, {15, []}, {80, []}] do
      results =
        group_resource
        |> Ash.Query.filter_input(id: low_id, highest_scoring_tags_alias: [score: score])
        |> Ash.read!(authorize?: true)

      assert Enum.map(results, & &1.id) == expected
    end

    assert [%{id: ^outer_id}] =
             group_resource
             |> Ash.Query.filter_input(
               id: outer_id,
               highest_scoring_tags_alias: [score: [is_nil: true]]
             )
             |> Ash.read!(authorize?: false)

    assert %{top_tag: %{id: ^shared_tag_id}} = Ash.load!(low, :top_tag, authorize?: true)

    for {input, expected} <- [
          {[score: 25], [low_id]},
          {[score: 15], []},
          {[score: 80], []},
          {shared_tag_id, [low_id]}
        ] do
      results =
        group_resource
        |> Ash.Query.filter_input(id: low_id, top_tag: input)
        |> Ash.read!(authorize?: true)

      assert Enum.map(results, & &1.id) == expected
    end

    assert [%{id: ^outer_id}] =
             group_resource
             |> Ash.Query.filter_input(id: outer_id, top_tag: [score: [is_nil: true]])
             |> Ash.read!(authorize?: true)

    assert [%{id: ^low_id}] = input_matches.(25, authorize?: true)
    assert [] == input_matches.(15, authorize?: true)
    assert [] == input_matches.(80, authorize?: true)

    assert [%{id: ^low_id}] =
             input_matches.(15, authorize?: true, actor: %{max_authorized_score: 20})

    assert [] == input_matches.(25, authorize?: true, actor: %{max_authorized_score: 20})
    assert [] == input_matches.(25, authorize?: true, actor: %{deny_all_tags: true})
    assert [%{id: ^low_id}] = input_matches.(80, authorize?: false)
    assert [] == input_matches.(25, authorize?: false)

    assert [%{id: ^low_id}] =
             group_resource
             |> Ash.Query.filter_input(id: low_id)
             |> Ash.Query.filter_input(
               Ash.Expr.expr(exists(highest_scoring_tags_alias.owner, minimum == 1))
             )
             |> Ash.read!(authorize?: true)

    assert [%{id: ^outer_id}] =
             group_resource
             |> Ash.Query.filter_input(
               Ash.Expr.expr(
                 subgroups.exists(
                   highest_scoring_tags_alias,
                   score == 25 and parent(minimum) == 2
                 )
               )
             )
             |> Ash.read!(authorize?: true)

    IO.puts(
      "PostgreSQL authorized the bounded selection before matching Spark resource input filters."
    )
  end

  if Ash.DataLayer.data_layer_can?(group_resource, :through_relationship_aggregate_windows) do
    low_id = low.id
    high_id = high.id

    assert [
             %{
               selected_count: 1,
               selected_low_score_count: 0,
               selected_any: true,
               selected_score_sum: 25,
               runner_up_score_sum: 15,
               runner_up_owner_count: 1,
               selected_first_score: 25,
               selected_scores: [25]
             },
             %{
               selected_count: 1,
               selected_low_score_count: 0,
               selected_any: true,
               selected_score_sum: 29,
               runner_up_score_sum: 25,
               runner_up_owner_count: 0,
               selected_first_score: 29,
               selected_scores: [29]
             }
           ] =
             Ash.load!(
               [low, high],
               [
                 :selected_count,
                 :selected_low_score_count,
                 :selected_any,
                 :selected_score_sum,
                 :runner_up_score_sum,
                 :runner_up_owner_count,
                 :selected_first_score,
                 :selected_scores
               ],
               authorize?: true
             )

    assert %{selected_score_sum: 15} =
             Ash.load!(low, :selected_score_sum,
               authorize?: true,
               actor: %{max_authorized_score: 20}
             )

    assert [%{id: ^low_id}] =
             Ash.read!(group_resource, action: :with_selected_aggregate, authorize?: true)

    assert [%{id: ^high_id}, %{id: ^low_id}] =
             group_resource
             |> Ash.Query.filter_input(id: [in: [low_id, high_id]])
             |> Ash.Query.sort(selected_score_sum: :desc)
             |> Ash.read!(authorize?: true)

    assert %{nested_parent_cutoff: 1, nested_source_cutoff: 0, nested_grandparent_cutoff: 1} =
             Ash.load!(
               outer,
               [:nested_parent_cutoff, :nested_source_cutoff, :nested_grandparent_cutoff],
               authorize?: true
             )

    IO.puts(
      "PostgreSQL loaded, filtered, and sorted Spark aggregates over authorized bounded selections."
    )
  end
else
  assert {:error, error} = Ash.load(low, :owners_of_highest_scoring_tags, authorize?: true)

  assert Exception.message(error) =~
           "Cannot apply the limit or offset of a nested through relationship"
end

cross_layer_path = Path.join(__DIR__, "cross_layer_selection.spark")

assert [] =
         Ash.SparkFile.Diagnostics.check([{cross_layer_path, File.read!(cross_layer_path)}],
           extensions: extensions,
           behaviors: behaviors
         )

Ecto.Adapters.SQL.query!(
  ParityRepo,
  "create table parity_cross_layer_parent (id uuid primary key, rank integer, parent_id uuid)",
  []
)

Application.put_env(:mnesia, :dir, String.to_charlist(Path.join(socket_dir, "mnesia")))
Ash.DataLayer.Mnesia.start(SparkExamples.CrossLayerSQL)

cross_parent = SparkExamples.CrossLayerSQL.Parent
cross_child = SparkExamples.CrossLayerSQL.Child

outer = Ash.create!(cross_parent, %{rank: 0})
low = Ash.create!(cross_parent, %{rank: 1, parent_id: outer.id})
high = Ash.create!(cross_parent, %{rank: 2, parent_id: outer.id})
invisible = Ash.create!(cross_parent, %{rank: -1, parent_id: outer.id})
empty = Ash.create!(cross_parent, %{rank: 3})

for {parent, score} <- [{low, 10}, {low, 20}, {low, 40}, {high, 30}, {invisible, 20}] do
  Ash.create!(cross_child, %{parent_id: parent.id, score: score, label: "Score #{score}"})
end

assert [
         %{top_child: %{score: 20}},
         %{top_child: %{score: 30}},
         %{top_child: nil}
       ] = Ash.load!([low, high, empty], :top_child, authorize?: true)

for {score, authorize?, expected} <- [
      {20, true, [low.id]},
      {10, true, []},
      {40, true, []},
      {40, false, [low.id]},
      {10, false, []}
    ],
    filter <- [[top_child: [score: score]], Ash.Expr.expr(exists(top_child, score == ^score))] do
  query = Ash.Query.filter_input(cross_parent, filter)
  assert query.valid?, inspect(query.errors)
  assert Enum.map(Ash.read!(query, authorize?: authorize?), & &1.id) == expected
end

empty_id = empty.id

assert [%{id: ^empty_id}] =
         cross_parent
         |> Ash.Query.filter_input(id: empty.id, top_child: [score: [is_nil: true]])
         |> Ash.read!(authorize?: true)

high_id = high.id

assert [%{id: ^high_id}] =
         cross_parent
         |> Ash.Query.filter_input(top_child: [score: 30])
         |> Ash.Query.sort(:rank)
         |> Ash.Query.limit(1)
         |> Ash.read!(authorize?: true)

low_id = low.id

assert [%{id: ^low_id}] =
         cross_parent
         |> Ash.Query.for_read(:with_top_score, %{score: 40})
         |> Ash.read!(authorize?: true)

outer_id = outer.id

assert [%{id: ^outer_id}] =
         cross_parent
         |> Ash.Query.for_read(:with_subgroup_top_score, %{score: 30})
         |> Ash.read!(authorize?: true)

assert [] ==
         cross_parent
         |> Ash.Query.for_read(:with_subgroup_top_score, %{score: 10})
         |> Ash.read!(authorize?: true)

IO.puts(
  "PostgreSQL-to-Mnesia Spark filters preserve each source's bounded selection before pagination."
)

bounded_cross_data_layer_aggregates? =
  Ash.DataLayer.data_layer_can?(cross_parent, :bounded_cross_data_layer_aggregates)

if local_adapters? do
  assert bounded_cross_data_layer_aggregates?,
         "The local AshPostgres build must support bounded cross data layer aggregates"
end

if bounded_cross_data_layer_aggregates? do
  aggregates = [
    :visible_score_count,
    :selected_high_score,
    :selected_first_score,
    :selected_scores,
    :has_selected_score,
    :selected_below_twenty,
    :selected_labels
  ]

  assert [
           %{
             visible_score_count: 2,
             selected_high_score: 20,
             selected_first_score: 20,
             selected_scores: [20, 10],
             has_selected_score: true,
             selected_below_twenty: 0,
             selected_labels: "Score 10, Score 20"
           },
           %{
             visible_score_count: 1,
             selected_high_score: 30,
             selected_first_score: 30,
             selected_scores: [30],
             has_selected_score: true
           },
           %{visible_score_count: 0, selected_first_score: nil, has_selected_score: false}
         ] = Ash.load!([low, high, empty], aggregates, authorize?: true)

  assert %{selected_subgroups: 1} = Ash.load!(outer, :selected_subgroups, authorize?: true)

  assert %{visible_score_count: 0, selected_first_score: nil, has_selected_score: false} =
           Ash.load!(low, aggregates, authorize?: true, actor: %{deny_cross_scores: true})

  assert [%{id: ^low_id}] =
           Ash.read!(cross_parent, action: :with_selected_scores, authorize?: true)

  assert [%{id: ^high_id}, %{id: ^low_id}] =
           cross_parent
           |> Ash.Query.filter_input(id: [in: [low.id, high.id]])
           |> Ash.Query.sort(selected_high_score: :desc)
           |> Ash.read!(authorize?: true)

  with_children = Ash.load!(outer, [subgroups: :top_two_children], authorize?: true)

  selected_children =
    for subgroup <- with_children.subgroups, child <- subgroup.top_two_children do
      {subgroup, child}
    end

  above_parent =
    Enum.count(selected_children, fn {parent, child} -> child.score > parent.rank * 10 end)

  above_source = Enum.count(selected_children, fn {_, child} -> child.score > outer.rank * 10 end)

  assert {above_parent, above_source} == {2, 3}

  assert %{
           above_parent_cutoff: ^above_parent,
           above_source_cutoff: ^above_source,
           above_ancestor_cutoff: 1
         } =
           Ash.load!(
             outer,
             [:above_parent_cutoff, :above_source_cutoff, :above_ancestor_cutoff],
             authorize?: true
           )

  IO.puts("PostgreSQL loaded, filtered, and sorted bounded Spark aggregates across Mnesia.")
end
