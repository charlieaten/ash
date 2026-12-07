# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.ExpressionTest do
  use ExUnit.Case, async: false

  import Ash.Expr, only: [expr: 1]

  @source """
  spark 1
  resource SparkExamples.Expression.Score do
      domain SparkExamples.Expression
      storage ets
      @score_defaults %{offset: implementation("scores:offset")}
      @fraction implementation("scores:fraction")
      ets do private? true end
      dsl do
          relationships do
              belongs_to :parent_score, SparkExamples.Expression.Score, attribute_type: integer
          end
          attributes do
              attribute :id, :integer, primary_key?: true, allow_nil?: false
              attribute :points, :integer, allow_nil?: false
              attribute :metadata, :map
              attribute :settled_on, :date, default: date(implementation("scores:settled_on"))
          end
          changes do
              change atomic_set(:points, expr(arg(:delta) + 5)), on: [:create],
                where: [action_is(:insert_global)]
          end
          actions do
              defaults [read]
              create :insert_global do
                  accept [:id]
                  argument :delta, :integer
              end
              read :by_parent do
                  filter expr do
                      not is_nil(parent_score_id)
                  end
                  prepare build(sort: [{Elixir.Ash.Sort.expr_sort(parent_score.points, {:integer, [min: 0]}), :desc}])
              end
              read :by_parent_inferred do
                  filter expr(not is_nil(parent_score_id))
                  prepare build(sort: [{Ash.Sort.expr_sort(parent_score.points), :desc}])
              end
              read :qualified do
                  argument :minimum, :integer, allow_nil?: false
                  filter Ash.Expr.where(
                      points >= ^Ash.Expr.arg("minimum"),
                      Ash.Expr.or_where(points == 3, points >= 10)
                  )
                  prepare build(sort: [{Ash.Expr.calc(points, type: :integer), :desc}])
              end
              read :bare do
                  argument :minimum, :integer, allow_nil?: false
                  filter expr points >= ^arg(:minimum) and
                      points != 6
                  prepare build(sort: [points: :desc])
              end
              read :bare_colon do
                  filter Ash.Expr.expr do: points == 10
              end
              read :with_account do
                  argument :account_id, :integer, allow_nil?: false
                  filter expr(metadata[:account]["id"] == ^arg(:account_id))
              end
              read :with_account_key do
                  argument :key, :string, allow_nil?: false
                  argument :account_id, :integer, allow_nil?: false
                  filter expr(metadata[[:account, ^arg(:key)]] == ^arg(:account_id))
              end
              read :with_account_path do
                  argument :path, :term, allow_nil?: false
                  argument :account_id, :integer, allow_nil?: false
                  filter expr(metadata[^arg(:path)] == ^arg(:account_id))
              end
              create :insert_with_offset do
                  accept [:id, :points]
                  change atomic_set(:points, expr((atomic_ref(:points) || 0) + 5))
              end
              update :advance do
                  accept []
                  argument :increment, :integer, allow_nil?: false
                  change atomic_update(points, expr do: points + ^arg("increment"))
                  change atomic_update(points, expr(^atomic_ref(:points) * 2))
              end
              create :save do
                  accept [id, points, parent_score_id, metadata]
                  upsert? true
                  upsert_fields [points]
                  upsert_condition expr(points!=upsert_conflict(:points))
              end
          end
          calculations do
              calculate :band, :string, expr(cond([do: (
                  # Continue the block on the next line.
                  ref(:points) >= 10 -> "high"
                  true ->
                      if(points not in [0, 1]) do
                          "middle"
                      else
                          "low"
                      end
              )]))
              calculate :show_summary, :boolean, expr(
                  if (points >= 10 or points == 3) and points != 10,
                      else: false,
                      do: true
              )
              calculate :label, :string, expr("do":
                  "Score " <> type(points, :string) <> " (" <> band <> ")"
              )
              calculate :template_label, :string, expr(
                  f"Score \#{points} (\#{band})"
              )
              calculate :bare_points, :integer, Ash.Expr.expr(points + 1)
              calculate :cast_points, :auto, expr(points |> type(:string))
              calculate :cast_array, {:array, :integer}, expr(type(["1", "2"], {:array, :integer}))
              calculate :bare_if, :integer, expr "do": if points >= 10, ["do": 1, 'else': 2]
              calculate :qualified_points, :integer, Ash.Expr.expr do
                  ^Ash.Expr.ref(:points) + 1
              end
              calculate :qualified_nested, :integer, Ash.Expr.expr(
                  Ash.Expr.expr(do: points + 2)
              )
              calculate :adjusted, :integer, expr(fragment(implementation("scores:increment"), points))
              calculate :boosted, :integer, expr(fragment(implementation("scores:boost"), points))
              calculate :threshold, :integer, expr(lazy(implementation(:"scores:threshold")))
              calculate :bound_literal, :map, expr(^%{
                implementation("scores:key") => {implementation("scores:offset"), [:local]}
              })
              calculate :constant_offset, :integer, expr(@score_defaults[:offset])
              calculate :fraction, :decimal, expr(^@fraction)
              calculate :next_date, :date, expr(
                lazy({Date, :add, [~D[2026-12-04], implementation("scores:offset")]})
              )
              calculate :value_map, :map, expr(%{"score" => points, "score": points + 1, label: band})
              calculate :score_from_map, :integer, expr(value_map["score"])
              calculate :account_id, :integer, expr(metadata[:account]["id"])
              calculate :pinned_score, :integer, expr(points + (^%{offset: 2})[:offset])
              calculate :pinned_match, :boolean, expr(points in ^[1, 3])
              calculate :pinned_module, :atom, expr(^__MODULE__)
              calculate :pinned_binding, :integer, expr(points + ^implementation("scores:offset"))
              calculate :range, :integer, expr(points * arg("factor")) do
                  argument :factor, :integer
              end
              calculate :doubled, :integer, expr(call(:range, factor: 2))
              calculate :explicit_parent_doubled, :integer,
                expr(call(:parent_score.range, factor: 2))
              calculate :"review-count", integer, expr(points * arg.factor) do
                  argument :factor, :integer
              end
              calculate :"review.count", integer, expr(points * arg.factor) do
                  argument :factor, :integer
              end
              calculate :hyphenated, :integer, expr(call(:"review-count", factor: 3))
              calculate :dotted, :integer, expr(call(:"review.count", factor: 4))
              calculate :parent_doubled, :integer, expr(
                  parent_score. # Use the parent calculation.
                      range(factor: 2)
              )
          end
      end
  end
  """

  defmodule NativeInterfaceSort do
    use Ash.Resource,
      domain: Ash.SparkFile.ExpressionTest.NativeInterfaceSortDomain,
      data_layer: Ash.DataLayer.Ets

    require Ash.Expr

    ets do
      private?(true)
    end

    attributes do
      uuid_primary_key :id
      attribute :points, :integer
    end

    changes do
      change atomic_set(:points, Ash.Expr.expr(^Ash.Expr.arg(:delta) + 5)),
        on: [:create],
        where: [action_is(:insert_global)]
    end

    actions do
      defaults [:read, create: [:points]]

      create :insert_global do
        accept []
        argument :delta, :integer
      end

      create :insert_with_offset do
        accept [:points]
        change atomic_set(:points, Ash.Expr.expr((^Ash.Expr.atomic_ref(:points) || 0) + 5))
      end
    end

    code_interface do
      define :highest,
        action: :read,
        default_options: [
          query: [
            filter: Ash.Expr.where(points > 0, points < 10),
            sort: [{Ash.Expr.calc(points * 2, type: :integer), :desc}]
          ]
        ]
    end
  end

  defmodule NativeInterfaceSortDomain do
    use Ash.Domain

    resources do
      resource Ash.SparkFile.ExpressionTest.NativeInterfaceSort
    end
  end

  test "interface query defaults run expression sorts and composed filters through Ash" do
    source = """
    spark 1
    resource SparkExamples.InterfaceExpressionSort.Score do
      storage ets
      domain SparkExamples.InterfaceExpressionSort
      ets do private? true end

      attributes do
        uuid_primary_key :id
        attribute :points, :integer
      end

      actions do defaults [:read, create: [:points]] end

      code_interface do
        define :highest do
          action :read
          default_options [query: [
            filter: where(points > 0, points < 10),
            sort: [{calc(points * 2, type: :integer), :desc}]
          ]]
        end
      end
    end
    """

    resource = SparkExamples.InterfaceExpressionSort.Score

    modules =
      [{"interface_sort.spark", source}] |> Ash.SparkFile.compile!() |> Code.compile_string()

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(resource)
      Ash.DataLayer.Ets.stop(NativeInterfaceSort)

      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    for implementation <- [resource, NativeInterfaceSort] do
      for points <- [3, 0, 8, 10, 1] do
        Ash.create!(implementation, %{points: points}, authorize?: false)
      end

      assert {:ok, records} = apply(implementation, :highest, [[authorize?: false]])
      assert Enum.map(records, & &1.points) == [8, 3, 1]
    end

    invalid = String.replace(source, "calc(points", "calc(pionts")

    assert [%{severity: :error, line: line, column: first, end_column: last, message: message}] =
             Ash.SparkFile.Diagnostics.check([{"interface_sort.spark", invalid}])

    assert message =~ "No such field pionts"

    assert binary_part(Enum.at(String.split(invalid, "\n"), line - 1), first, last - first) ==
             "pionts"
  end

  test "explicit expression calls require a function name symbol" do
    source = """
    spark 1
    resource Example.Score do
        domain Example
        calculations do
            calculate :doubled, :integer, expr(call("range", factor: 2))
        end
    end
    """

    error =
      assert_raise CompileError,
                   ~r/expected call\(:name, ...\) with an Ash expression name/,
                   fn ->
                     Ash.SparkFile.compile!([{"invalid_call.spark", source}])
                   end

    assert error.file == "invalid_call.spark"
    assert error.line == 5
  end

  test "an expression reports direct host captures at the ampersand" do
    source = """
    spark 1
    resource SparkExamples.Capture do
      storage embedded
      calculations do
        calculate :absolute, :integer, expr(fragment(&:erlang.abs/1, -3))
      end
    end
    """

    line = source |> String.split("\n") |> Enum.at(4)
    {column, 1} = :binary.match(line, "&")
    end_column = column + 1

    assert [
             %{
               line: 5,
               column: ^column,
               end_column: ^end_column,
               message: "reference a named host function with implementation(name)"
             }
           ] = Ash.SparkFile.Diagnostics.check([{"expression_capture.spark", source}])
  end

  test "incompatible expression bindings report the Spark declaration" do
    for {expression, binding, message} <- [
          {"lazy(implementation(broken))", &String.trim/1,
           "lazy implementation 'broken' requires a remote capture of arity 0 or an MFA"},
          {"fragment(implementation(broken), title)", String,
           "fragment implementation 'broken' requires a string, remote capture, or MFA"},
          {~s|fragment(implementation(broken), title, "!")|, &String.trim/1,
           "fragment implementation 'broken' has arity 1, got 2 arguments"}
        ] do
      source = """
      spark 1
      resource SparkExamples.InvalidExpressionBinding do
        storage embedded
        attributes do attribute :title, :string end
        calculations do
          calculate :adjusted, :string, expr(#{expression})
        end
      end
      """

      assert [%{line: 6, severity: :error, message: ^message}] =
               Ash.SparkFile.Diagnostics.check([{"binding.spark", source}],
                 bindings: %{"broken" => binding}
               )
    end
  end

  test "generated Ash evaluates conditionals, templates, maps, and named host implementations" do
    load_score!()

    high = save!(%{id: 1, points: 10})
    middle = save!(%{id: 2, points: 3, parent_score_id: high.id})
    low = save!(%{id: 3, points: 1})

    assert [high, middle, low] =
             Ash.load!([high, middle, low], [
               :band,
               :show_summary,
               :adjusted,
               :threshold,
               :bound_literal,
               :constant_offset,
               :fraction,
               :next_date,
               :boosted,
               :value_map,
               :score_from_map,
               :pinned_score,
               :pinned_match,
               :pinned_module,
               :pinned_binding,
               :doubled,
               :hyphenated,
               :dotted,
               :parent_doubled,
               :explicit_parent_doubled
             ])

    assert Enum.map([high, middle, low], & &1.band) == ["high", "middle", "low"]
    assert Enum.map([high, middle, low], & &1.show_summary) == [false, true, false]
    assert high.adjusted == 11
    assert high.threshold == 10
    assert high.bound_literal == %{offset: {4, [:local]}}
    assert high.constant_offset == 4
    assert Decimal.eq?(high.fraction, Decimal.new("0.25"))
    assert high.settled_on == ~D[2026-12-04]
    assert high.next_date == ~D[2026-12-08]
    assert high.boosted == 15
    assert high.value_map == %{"score" => 10, score: 11, label: "high"}
    assert high.score_from_map == 10
    assert high.pinned_score == 12
    assert high.pinned_module == SparkExamples.Expression.Score
    assert high.pinned_binding == 14
    assert Enum.map([high, middle, low], & &1.pinned_match) == [false, true, true]
    assert middle.doubled == 6
    assert middle.hyphenated == 9
    assert middle.dotted == 12
    assert middle.parent_doubled == 20
    assert middle.explicit_parent_doubled == 20
  end

  test "string templates match native Ash interpolation in a stored resource" do
    load_score!()
    score = save!(%{id: 7, points: 10})

    loaded = Ash.load!(score, [:label, :band, :template_label])
    native = expr("Score #{points} (#{band})")

    assert "Score 10 (high)" == loaded.template_label
    assert loaded.template_label == loaded.label

    assert loaded.template_label ==
             Ash.Expr.eval!(native, record: loaded, resource: SparkExamples.Expression.Score)
  end

  test "typed keyword options in Spark expressions execute like native Ash" do
    source = """
    spark 1
    resource SparkExamples.Expression.Words do
      storage embedded
      attributes do
        attribute :title, :string
      end
      calculations do
        calculate :inline, {:array, :string}, expr(string_split(title, " ", trim?: true))
        calculate :explicit, {:array, :string}, expr(string_split(title, " ", [trim?: true]))
        calculate :piped, {:array, :string}, expr(title |> string_split(" ", trim?: true))
        calculate :folded, :string, expr(case_fold(title, enabled?: true))
      end
    end
    """

    modules = Code.compile_string(Ash.SparkFile.compile!([{"words.spark", source}]))
    resource = SparkExamples.Expression.Words
    record = struct(resource, title: "  Spark  DSL  ")

    on_exit(fn ->
      for {module, _} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    native = expr(string_split(title, " ", trim?: true))
    expected = Ash.Expr.eval!(native, record: record, resource: resource)
    assert expected == ["Spark", "DSL"]

    for calculation <- [:inline, :explicit, :piped] do
      assert Ash.calculate!(record, calculation) == expected
    end

    native = expr(case_fold(title, enabled?: true))
    assert Ash.Expr.eval!(native, record: record, resource: resource) == "  spark  dsl  "
    assert Ash.calculate!(record, :folded) == "  spark  dsl  "
  end

  test "a portable Ash date expression replaces a host clock call in a calculation" do
    source = """
    spark 1
    resource SparkExamples.Expression.Deadline do
      storage embedded
      attributes do attribute :deadline, :date end
      calculations do
        calculate :overdue?, :boolean, expr(if(is_nil(deadline), false, deadline < today()))
      end
    end
    """

    modules = Code.compile_string(Ash.SparkFile.compile!([{"deadline.spark", source}]))
    resource = SparkExamples.Expression.Deadline

    on_exit(fn ->
      for {module, _} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    today = Date.utc_today()
    native = expr(if(is_nil(deadline), false, deadline < ^today))

    for deadline <- [nil, Date.add(today, -1), Date.add(today, 1)] do
      record = struct(resource, deadline: deadline)

      assert Ash.calculate!(record, :overdue?) ==
               Ash.Expr.eval!(native, record: record, resource: resource)
    end
  end

  test "ash executes a generated upsert condition against the conflict row" do
    load_score!()

    assert %{points: 3} = save!(%{id: 4, points: 3})
    skipped = save!(%{id: 4, points: 3})
    assert Ash.Resource.get_metadata(skipped, :upsert_skipped)
    updated = save!(%{id: 4, points: 4})
    refute Ash.Resource.get_metadata(updated, :upsert_skipped)
    assert updated.points == 4
  end

  test "a resource base-filter expression from a Spark fragment applies to every read" do
    source = """
    spark 1
    fragment SparkExamples.BaseFilter.ActiveOnly for resource do
      resource do
        base_filter expr(is_nil(archived_at))
      end
    end
    resource SparkExamples.BaseFilter.Note do
      domain SparkExamples.BaseFilter
      storage ets
      use_options fragments: [SparkExamples.BaseFilter.ActiveOnly]
      attributes do
        uuid_primary_key :id
        attribute :archived_at, :utc_datetime, public?: true
      end
      actions do
        defaults [:read, create: [:archived_at]]
        read :explicit
      end
    end
    """

    modules =
      [{"base_filter.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string()

    resource = SparkExamples.BaseFilter.Note

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(resource)

      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert %{id: visible} = Ash.create!(resource, %{})

    assert %{archived_at: ~U[2026-01-01 00:00:00Z]} =
             Ash.create!(resource, %{archived_at: ~U[2026-01-01 00:00:00Z]})

    assert [%{id: ^visible}] = Ash.read!(resource)
    assert [%{id: ^visible}] = Ash.read!(resource, action: :explicit)
  end

  test "Ash upserts through a filtered identity declared in Spark" do
    source = """
    spark 1
    resource SparkExamples.FilteredIdentity.Note do
      domain SparkExamples.FilteredIdentity
      storage ets

      attributes do
        uuid_primary_key :id
        attribute :title, :string, public?: true
        attribute :note, :string, public?: true
        attribute :active?, :boolean, public?: true
      end

      identities do
        identity :active_title, :title do
          where expr(active? == true)
          eager_check? true
          eager_check_with SparkExamples.FilteredIdentity
          pre_check? true
          pre_check_with SparkExamples.FilteredIdentity
        end
      end

      actions do
        defaults [:read]
        create :save do
          accept [:title, :note, :active?]
          upsert? true
          upsert_identity :active_title
          upsert_fields [:note]
        end
        create :save_replacement do
          accept [:title, :note, :active?]
          upsert? true
          upsert_identity :active_title
          upsert_fields {:replace, [:note]}
        end
        create :save_except_note do
          accept [:title, :note, :active?]
          upsert? true
          upsert_identity :active_title
          upsert_fields {:replace_all_except, [:id, :note]}
        end
      end
    end
    """

    modules =
      [{"filtered_identity.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string()

    resource = SparkExamples.FilteredIdentity.Note

    assert [
             %{
               eager_check?: true,
               eager_check_with: SparkExamples.FilteredIdentity,
               pre_check?: true,
               pre_check_with: SparkExamples.FilteredIdentity
             }
           ] =
             Ash.Resource.Info.identities(resource)

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(resource)

      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert %{id: archived} =
             Ash.create!(resource, %{title: "Shared", note: "Archived", active?: false},
               action: :save
             )

    assert %{id: active} =
             Ash.create!(resource, %{title: "Shared", note: "Active", active?: true},
               action: :save
             )

    assert active != archived

    assert %{id: ^active, note: "Updated"} =
             Ash.create!(resource, %{title: "Shared", note: "Updated", active?: true},
               action: :save
             )

    assert %{id: ^active, note: "Updated"} =
             Ash.create!(resource, %{title: "Shared", note: "Ignored", active?: true},
               action: :save_except_note
             )

    assert %{id: ^active, note: "Replaced"} =
             Ash.create!(resource, %{title: "Shared", note: "Replaced", active?: true},
               action: :save_replacement
             )

    assert Enum.sort(Enum.map(Ash.read!(resource), & &1.note)) == ["Archived", "Replaced"]
  end

  test "atomic_ref on insert reads pending attribute values like native Ash" do
    load_score!()

    for {id, values, expected} <- [{15, %{points: 10}, 15}, {16, %{}, 5}] do
      assert %{points: ^expected} =
               Ash.create!(NativeInterfaceSort, values, action: :insert_with_offset)

      assert %{points: ^expected} =
               Ash.create!(SparkExamples.Expression.Score, Map.put(values, :id, id),
                 action: :insert_with_offset
               )
    end
  end

  test "a guarded resource-wide change reads action arguments like native Ash" do
    load_score!()

    assert %{points: 15} =
             Ash.create!(NativeInterfaceSort, %{delta: 10}, action: :insert_global)

    assert %{points: 15} =
             Ash.create!(SparkExamples.Expression.Score, %{id: 17, delta: 10},
               action: :insert_global
             )
  end

  test "a declarative atomic update uses the action argument and the preceding atomic value" do
    load_score!()
    score = save!(%{id: 9, points: 3})

    assert %{points: 10} = Ash.update!(score, %{increment: 2}, action: :advance)
    assert %{points: 10} = Ash.get!(SparkExamples.Expression.Score, score.id)
  end

  test "a Spark calculation uses the native application-defined expression" do
    source = """
    spark 1
    resource SparkExamples.Expressions.Custom do
      domain SparkExamples.Expressions
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      actions do
        defaults [read, create: [:title]]
      end
      calculations do
        calculate :similarity, :float, expr(jaro_distance(title, "Edition"))
      end
    end
    """

    modules =
      [{"custom_expression.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string()

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    record = Ash.create!(SparkExamples.Expressions.Custom, %{title: "Editorial"})
    expected = String.jaro_distance("Editorial", "Edition")
    assert %{similarity: ^expected} = Ash.load!(record, :similarity)
  end

  test "dotted Ash functions load local references and preserve parent scope" do
    source = """
    spark 1
    resource SparkExamples.Expression.DottedPost do
      domain SparkExamples.Expression.DottedDomain
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string, public?: true
        attribute :enabled?, :boolean, public?: true
      end
      relationships do
        belongs_to :ancestor, __MODULE__, attribute_public?: true
      end
      actions do
        defaults [:read, create: [:title, :enabled?, :ancestor_id]]
        read :matching do
          filter expr(exists(ancestor, ancestor.contains(parent(ref(:title)), ref(:title))))
        end
        read :folded do
          filter expr(ancestor.case_fold(title, enabled?: true) == "ada")
        end
        read :conditional do
          filter expr(ancestor.if(enabled?, title, "disabled") == "Ada")
        end
        read :constant_conditional do
          filter expr(ancestor.if(false, missing_field, title) == "Ada")
        end
      end
    end
    """

    modules = Code.compile_string(Ash.SparkFile.compile!([{"dotted_functions.spark", source}]))

    on_exit(fn ->
      for {module, _} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    resource = SparkExamples.Expression.DottedPost
    grandparent = Ash.create!(resource, %{title: "Ada", enabled?: true})
    parent = Ash.create!(resource, %{title: "Different", ancestor_id: grandparent.id})
    matching = Ash.create!(resource, %{title: "Ada’s post", ancestor_id: parent.id})
    Ash.create!(resource, %{title: "Unrelated title", ancestor_id: parent.id})

    assert [%{id: id}] = resource |> Ash.Query.for_read(:matching) |> Ash.read!()
    assert id == matching.id

    parent_id = parent.id

    for action <- [:folded, :conditional, :constant_conditional] do
      assert [%{id: ^parent_id}] = resource |> Ash.Query.for_read(action) |> Ash.read!()
    end

    native_conditional = expr(ancestor.if(enabled?, title, "disabled") == "Ada")

    assert [%{id: ^parent_id}] =
             resource |> Ash.Query.do_filter(native_conditional) |> Ash.read!()

    matching_id = matching.id
    native = expr(exists(ancestor, ancestor.contains(parent(title), title)))

    assert [%{id: ^matching_id}] =
             resource |> Ash.Query.do_filter(native) |> Ash.read!()
  end

  test "a read action sorts by a calculation on a related record" do
    load_score!()

    high = save!(%{id: 10, points: 10})
    low = save!(%{id: 11, points: 1})

    save!(%{id: 12, points: 1, parent_score_id: high.id})
    save!(%{id: 13, points: 100, parent_score_id: low.id})

    for action <- [:by_parent, :by_parent_inferred] do
      scores = Ash.read!(SparkExamples.Expression.Score, action: action)
      assert Enum.map(scores, & &1.id) == [12, 13]
    end
  end

  test "calculation inputs filled at runtime do not produce editor errors" do
    source = """
    spark 1
    resource SparkExamples.ExpressionInputs.Post do
      domain SparkExamples.ExpressionInputs
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      calculations do
        calculate :render, :string, expr(title) do
          argument :limit, :integer, allow_nil?: false, allow_expr?: false
        end

        calculate :composed, :string, expr(render(limit: arg(:limit))) do
          argument :limit, :integer, allow_nil?: false
        end
      end
    end
    """

    resource = SparkExamples.ExpressionInputs.Post

    on_exit(fn ->
      for module <- [resource, SparkExamples.ExpressionInputs] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [] = Ash.SparkFile.Diagnostics.check([{"expression_inputs.spark", source}])

    assert {:ok, "Hello"} =
             Ash.calculate(struct!(resource, title: "Hello"), :composed, args: %{limit: 2})
  end

  test "native read preparations sort by a parameterized calculation" do
    source = """
    spark 1
    resource SparkExamples.ParameterizedSort.Post do
      domain SparkExamples.ParameterizedSort
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :score, :integer
      end
      calculations do
        calculate :rank, :integer, expr(score * arg(:weight)) do
          argument :weight, :integer, allow_nil?: false
        end
      end
      actions do
        defaults [read, create: [:score]]
        read :ordered do
          prepare build(sort: [rank: {%{weight: -1}, :asc}])
        end
      end
    end
    """

    resource = SparkExamples.ParameterizedSort.Post

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(resource)

      for module <- [resource, SparkExamples.ParameterizedSort] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [] = Ash.SparkFile.Diagnostics.check([{"parameterized_sort.spark", source}])
    assert %{score: 1} = Ash.create!(resource, %{score: 1})
    assert %{score: 3} = Ash.create!(resource, %{score: 3})
    assert [%{score: 3}, %{score: 1}] = Ash.read!(resource, action: :ordered)
  end

  test "build uses native selection, limits, and offsets on the prepared query" do
    source = """
    spark 1
    resource SparkExamples.PreparedQuery.Post do
      domain SparkExamples.PreparedQuery
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :points, :integer
        attribute :label, :string
      end
      actions do
        defaults [read, create: [:points, :label]]
        read :ranked do
          prepare build(limit: nil, offset: nil, context: nil)
          prepare build(sort: [points: :desc], select: [:points], limit: 1, offset: 1)
        end
      end
    end
    """

    resource = SparkExamples.PreparedQuery.Post

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(resource)

      for module <- [resource, SparkExamples.PreparedQuery] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [] = Ash.SparkFile.Diagnostics.check([{"prepared_query.spark", source}])

    for points <- [1, 2, 3], do: Ash.create!(resource, %{points: points, label: "Post"})

    assert [%{points: 2, label: %Ash.NotLoaded{}}] = Ash.read!(resource, action: :ranked)
  end

  test "prepared query aggregates hydrate destination and parent references through Ash" do
    path = Path.join(__DIR__, "fixtures/prepared_aggregate.spark")
    source = File.read!(path)
    parent = SparkExamples.PreparedAggregate.Parent
    child = SparkExamples.PreparedAggregate.Child

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(parent)
      Ash.DataLayer.Ets.stop(child)

      for module <- [
            parent,
            child,
            SparkExamples.PreparedAggregate,
            SparkExamples.InvalidPreparedAggregate.Parent,
            SparkExamples.InvalidPreparedAggregate.Child,
            SparkExamples.InvalidPreparedAggregate
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [] = Ash.SparkFile.Diagnostics.check([{path, source}])
    matching = Ash.create!(parent, %{title: "good"})
    other = Ash.create!(parent, %{title: "elsewhere"})

    for {owner, label} <- [{matching, "good"}, {matching, "bad"}, {other, "good"}] do
      Ash.create!(child, %{parent_id: owner.id, label: label})
    end

    assert %{aggregates: %{matches: 1, all_matches: 2} = spark} =
             parent
             |> Ash.read!(action: :ranked)
             |> Enum.find(&(&1.id == matching.id))

    native =
      parent
      |> Ash.Query.aggregate(:matches, :count, :children,
        query: [filter: expr(label == "good")],
        join_filters: %{[:children] => expr(label != "skip")}
      )
      |> Ash.Query.aggregate(:all_matches, :count, child,
        query: [filter: expr(label == parent(title))]
      )
      |> Ash.read!()
      |> Enum.find(&(&1.id == matching.id))

    assert native.aggregates == spark

    invalid =
      source
      |> String.replace(
        "SparkExamples.PreparedAggregate",
        "SparkExamples.InvalidPreparedAggregate"
      )
      |> String.replace("label ==", "missing_label ==", global: false)

    assert [%{line: line, column: first, end_column: last, severity: :error, message: message}] =
             Ash.SparkFile.Diagnostics.check([{path, invalid}])

    text = Enum.at(String.split(invalid, "\n"), line - 1)
    assert binary_part(text, first, last - first) == "missing_label"
    assert message =~ "SparkExamples.InvalidPreparedAggregate.Child"
  end

  test "native reads load relationship calculations with declared inputs and aliases" do
    source = """
    spark 1
    resource SparkExamples.ParameterizedLoad.Child do
      domain SparkExamples.ParameterizedLoad
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      relationships do belongs_to :parent, SparkExamples.ParameterizedLoad.Parent end
      actions do defaults [read, create: [:title, :parent_id]] end
      calculations do
        calculate :label, :string, expr(title <> arg(:suffix)) do
          argument :suffix, :string, allow_nil?: false
        end
      end
    end
    resource SparkExamples.ParameterizedLoad.Parent do
      domain SparkExamples.ParameterizedLoad
      storage ets
      attributes do uuid_primary_key :id end
      relationships do has_many :children, SparkExamples.ParameterizedLoad.Child end
      actions do
        defaults [read, create: []]
        read :with_labels do
          prepare build(strict_load: [children: [label: %{as: :banner, suffix: "!"}]])
        end
      end
    end
    """

    parent = SparkExamples.ParameterizedLoad.Parent
    child = SparkExamples.ParameterizedLoad.Child

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(parent)
      Ash.DataLayer.Ets.stop(child)

      for module <- [parent, child, SparkExamples.ParameterizedLoad] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [] = Ash.SparkFile.Diagnostics.check([{"parameterized_load.spark", source}])
    record = Ash.create!(parent, %{})
    Ash.create!(child, %{title: "Hello", parent_id: record.id})

    assert [%{children: [%{calculations: %{banner: "Hello!"}}]}] =
             Ash.read!(parent, action: :with_labels)
  end

  test "write changes select attributes and load related calculations through native Ash" do
    source = """
    spark 1
    resource SparkExamples.WriteSelection.Author do
      domain SparkExamples.WriteSelection
      storage ets
      ets do private? true end

      attributes do
        uuid_primary_key :id
        attribute :name, :string
      end

      actions do
        defaults [:read, create: [:name]]
      end

      calculations do
        calculate :display, :string, expr(arg(:prefix) <> name) do
          argument :prefix, :string, allow_nil?: false
        end
      end
    end

    resource SparkExamples.WriteSelection.Post do
      domain SparkExamples.WriteSelection
      storage ets
      ets do private? true end

      attributes do
        uuid_primary_key :id
        attribute :title, :string
        attribute :body, :string
        attribute :teaser, :string
      end

      relationships do
        belongs_to :author, SparkExamples.WriteSelection.Author
      end

      pipelines do
        pipeline :article do
          change load([author: [display: [prefix: "By-"]]])
        end
      end

      actions do
        defaults [:read, create: [:title, :body, :teaser, :author_id]]

        update :native_reference do
          require_atomic? false
          accept [:title]
        end

        update :publish do
          require_atomic? false
          accept [:title]
          change select([:title])
          change ensure_selected([:teaser, :author_id])
          pipe_through :article
        end
      end
    end
    """

    author = SparkExamples.WriteSelection.Author
    post = SparkExamples.WriteSelection.Post

    on_exit(fn ->
      for module <- [author, post, SparkExamples.WriteSelection] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [] = Ash.SparkFile.Diagnostics.check([{"write_selection.spark", source}])
    owner = Ash.create!(author, %{name: "Grace"})

    record =
      Ash.create!(post, %{title: "Draft", body: "Text", teaser: "Preview", author_id: owner.id})

    native =
      record
      |> Ash.Changeset.for_update(:native_reference, %{title: "Ready"})
      |> Ash.Changeset.select([:title])
      |> Ash.Changeset.ensure_selected([:teaser, :author_id])
      |> Ash.Changeset.load(author: [display: [prefix: "By-"]])
      |> Ash.update!()

    published = Ash.update!(record, %{title: "Ready"}, action: :publish)

    assert Map.take(native, [:title, :body, :teaser, :author]) ==
             Map.take(published, [:title, :body, :teaser, :author])

    assert %{
             title: "Ready",
             body: %Ash.NotLoaded{},
             teaser: "Preview",
             author: %{display: "By-Grace"}
           } =
             published

    invalid =
      source
      |> String.replace("select([:title])", "select([:titel])")
      |> String.replace("ensure_selected([:teaser", "ensure_selected([:teasre")
      |> String.replace(~s|display: [prefix: "By-"]|, ~s|:naem, display: [prefxi: "By-"]|)

    diagnostics =
      [{"write_selection.spark", invalid}]
      |> Ash.SparkFile.Diagnostics.check()
      |> Enum.sort_by(&{&1.line, &1.column})

    assert Enum.map(diagnostics, fn item ->
             assert item.severity == :error
             text = Enum.at(String.split(invalid, "\n"), item.line - 1)
             binary_part(text, item.column, item.end_column - item.column)
           end) == [":naem", "prefxi", ":titel", ":teasre"]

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

    assert ":title" in complete.("change select([", ":")
    refute ":author" in complete.("change select([", ":")
    assert ":teaser" in complete.("change ensure_selected([", ":")
    assert complete.("change load([author: [", ":") == [":display", ":id", ":name"]
    assert complete.("change load([author: [display: [", "") == ["as", "prefix"]
  end

  defmodule CopyAnnotation do
    use Ash.Resource.Calculation

    @impl true
    def load(_query, _opts, _context), do: [:annotation]

    @impl true
    def calculate(records, _opts, _context), do: Enum.map(records, & &1.annotation)
  end

  test "typed loads follow embedded values and calculation results" do
    source = """
    spark 1
    resource SparkExamples.TypedLoads.Note do
      storage embedded

      attributes do
        attribute :text, :string, public?: true
      end

      calculations do
        calculate :summary, :string, expr(text <> "!")
      end
    end

    new_type SparkExamples.TypedLoads.NoteType do
      subtype_of SparkExamples.TypedLoads.Note
    end

    resource SparkExamples.TypedLoads.Post do
      domain SparkExamples.TypedLoads
      storage ets
      ets do private? true end

      attributes do
        uuid_primary_key :id
        attribute :label, :string
        attribute :annotation, SparkExamples.TypedLoads.Note
        attribute :history, {:array, SparkExamples.TypedLoads.NoteType}
      end

      calculations do
        calculate :preview, SparkExamples.TypedLoads.Note, #{inspect(CopyAnnotation)}
      end

      actions do
        defaults [:read, create: [:label, :annotation, :history]]

        read :with_notes do
          prepare build(load: [annotation: [:summary], history: [:summary], preview: {%{}, [:summary]}])
        end
      end
    end
    """

    post = SparkExamples.TypedLoads.Post

    on_exit(fn ->
      for module <- [
            post,
            SparkExamples.TypedLoads.Note,
            SparkExamples.TypedLoads.NoteType,
            SparkExamples.TypedLoads
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [] = Ash.SparkFile.Diagnostics.check([{"typed_load.spark", source}])
    record = Ash.create!(post, %{annotation: %{text: "First"}, history: [%{text: "Previous"}]})

    native =
      Ash.get!(post, record.id,
        load: [annotation: [:summary], history: [:summary], preview: {%{}, [:summary]}]
      )

    assert [loaded] = Ash.read!(post, action: :with_notes)

    assert Map.take(loaded, [:annotation, :history, :preview]) ==
             Map.take(native, [:annotation, :history, :preview])

    assert %{
             annotation: %{summary: "First!"},
             history: [%{summary: "Previous!"}],
             preview: %{summary: "First!"}
           } =
             loaded

    invalid =
      source
      |> String.replace("annotation: [:summary]", "annotation: [:sumary]")
      |> String.replace("history: [:summary]", "history: [:bad_history]")
      |> String.replace(
        "preview: {%{}, [:summary]}",
        "preview: {%{}, [:bad_preview]}, label: [:text]"
      )

    diagnostics =
      [{"typed_load.spark", invalid}]
      |> Ash.SparkFile.Diagnostics.check()
      |> Enum.sort_by(&{&1.line, &1.column})

    assert Enum.map(diagnostics, fn item ->
             assert item.severity == :error
             line = Enum.at(String.split(invalid, "\n"), item.line - 1)
             binary_part(line, item.column, item.end_column - item.column)
           end) == [":sumary", ":bad_history", ":bad_preview", "label"]

    for marker <- ["annotation: [", "history: [", "preview: {%{}, ["] do
      [prefix, _rest] = String.split(source, marker, parts: 2)

      items =
        Ash.SparkFile.Completion.items(
          prefix <> marker <> ":",
          [],
          %{},
          fn -> [source] end,
          source
        )

      assert Enum.map(items, & &1.label) == [":summary", ":text"]
    end
  end

  test "union loads resolve each declared member before validating nested fields" do
    source = """
    spark 1
    resource SparkExamples.UnionLoads.Note do
      storage embedded

      attributes do
        attribute :kind, :string, public?: true
        attribute :text, :string, public?: true
      end

      calculations do
        calculate :summary, :string, expr(text <> "!")
      end
    end

    resource SparkExamples.UnionLoads.Glossary do
      storage embedded

      attributes do
        attribute :caption, :string, public?: true
      end

      calculations do
        calculate :summary, :string, expr(caption <> "!")
      end
    end

    new_type SparkExamples.UnionLoads.Payload do
      subtype_of :union
      constraints [
        types: [
          note: [type: SparkExamples.UnionLoads.Note, tag: :kind, tag_value: "note"],
          notes: [type: {:array, SparkExamples.UnionLoads.Note}],
          glossary: [type: SparkExamples.UnionLoads.Glossary, tag: :caption, tag_value: "Term"],
          plain: [type: :string]
        ]
      ]
    end

    resource SparkExamples.UnionLoads.Post do
      domain SparkExamples.UnionLoads
      storage ets
      ets do private? true end

      attributes do
        uuid_primary_key :id
        attribute :content, SparkExamples.UnionLoads.Payload
      end

      actions do
        defaults [:read, create: [:content]]

        read :with_notes do
          prepare build(load: [content: [note: [:summary], notes: [:summary], glossary: [:summary]]])
        end

        read :wildcard do
          prepare build(load: [content: ["*": [:summary]]])
        end
      end
    end
    """

    post = SparkExamples.UnionLoads.Post

    on_exit(fn ->
      for module <- [
            post,
            SparkExamples.UnionLoads.Note,
            SparkExamples.UnionLoads.Glossary,
            SparkExamples.UnionLoads.Payload,
            SparkExamples.UnionLoads
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [] = Ash.SparkFile.Diagnostics.check([{"union_load.spark", source}])
    Ash.create!(post, %{content: %{kind: "note", text: "First"}})

    Ash.create!(post, %{
      content: %Ash.Union{type: :notes, value: [%{kind: "note", text: "Second"}]}
    })

    Ash.create!(post, %{content: %Ash.Union{type: :glossary, value: %{caption: "Term"}}})
    contents = fn records -> Map.new(records, &{&1.content.type, &1.content.value}) end

    assert contents.(Ash.read!(post, action: :wildcard)) ==
             contents.(Ash.read!(post, load: [content: [*: [:summary]]]))

    Ash.create!(post, %{content: "Plain"})

    assert {:error, %Ash.Error.Invalid{}} = Ash.read(post, action: :wildcard)
    assert {:error, %Ash.Error.Invalid{}} = Ash.read(post, load: [content: [*: [:summary]]])

    native =
      Ash.read!(post,
        load: [content: [note: [:summary], notes: [:summary], glossary: [:summary]]]
      )

    spark = Ash.read!(post, action: :with_notes)
    assert contents.(spark) == contents.(native)

    assert %{
             note: %{summary: "First!"},
             notes: [%{summary: "Second!"}],
             glossary: %{summary: "Term!"},
             plain: "Plain"
           } =
             contents.(spark)

    invalid =
      String.replace(
        source,
        "note: [:summary], notes: [:summary]",
        "noet: [:summary], notes: [:sumary]"
      )

    diagnostics = Ash.SparkFile.Diagnostics.check([{"union_load.spark", invalid}])

    assert Enum.sort(
             Enum.map(diagnostics, fn item ->
               assert item.severity == :error
               line = Enum.at(String.split(invalid, "\n"), item.line - 1)
               binary_part(line, item.column, item.end_column - item.column)
             end)
           ) == [":sumary", "noet"]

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

    assert complete.("content: [", "") == ["*", "glossary", "note", "notes", "plain"]
    assert complete.("note: [:summary], notes: [", ":") == [":kind", ":summary", ":text"]
    assert complete.(~s|"*": [|, "") == [":summary"]
    assert complete.(~s|"*": [|, ":") == [":summary"]

    shared_typo = String.replace(source, ~s|"*": [:summary]|, ~s|"*": [:unknown]|)

    assert [%{message: message}] =
             Ash.SparkFile.Diagnostics.check([{"union_load.spark", shared_typo}])

    assert message =~ ":unknown is not a valid load"

    data_dependent = String.replace(source, ~s|"*": [:summary]|, ~s|"*": [:caption]|)
    assert [] = Ash.SparkFile.Diagnostics.check([{"union_load.spark", data_dependent}])
  end

  test "native cast expressions and inferred calculation types run through Ash" do
    load_score!()
    score = save!(%{id: 30, points: 12})

    assert %{type: Ash.Type.String} =
             Ash.Resource.Info.calculation(SparkExamples.Expression.Score, :cast_points)

    assert %{cast_points: "12", cast_array: [1, 2]} =
             Ash.load!(score, [:cast_points, :cast_array])
  end

  test "bare expression bodies in Ash filters leave following declarations intact" do
    load_score!()
    save!(%{id: 31, points: 3})
    save!(%{id: 32, points: 6})
    high = save!(%{id: 33, points: 10})

    resource = SparkExamples.Expression.Score
    query = Ash.Query.for_read(resource, :bare, %{minimum: 3})
    assert Enum.map(Ash.read!(query), & &1.id) == [33, 31]
    assert [%{id: 33}] = Ash.read!(resource, action: :bare_colon)
    assert %{bare_points: 11, bare_if: 1} = Ash.load!(high, [:bare_points, :bare_if])
  end

  test "bracket access builds the same path as native Ash in filters and calculations" do
    load_score!()
    account = save!(%{id: 24, points: 3, metadata: %{"account" => %{id: 21}}})
    save!(%{id: 25, points: 4, metadata: %{account: %{"id" => 42}}})
    save!(%{id: 26, points: 5, metadata: %{}})

    resource = SparkExamples.Expression.Score
    query = Ash.Query.for_read(resource, :with_account, %{account_id: 21})
    assert [%{id: 24}] = Ash.read!(query)

    dynamic_query = Ash.Query.for_read(resource, :with_account_key, %{key: "id", account_id: 42})
    assert [%{id: 25}] = Ash.read!(dynamic_query)

    path_query =
      Ash.Query.for_read(resource, :with_account_path, %{path: [:account, "id"], account_id: 42})

    assert [%{id: 25}] = Ash.read!(path_query)
    assert Ash.load!(account, :account_id).account_id == 21

    assert %{calculation: {Ash.Resource.Calculation.Expression, options}} =
             Ash.Resource.Info.calculation(resource, :account_id)

    assert options[:expr] == expr(metadata[:account]["id"])
  end

  test "qualified Ash.Expr helpers run through filters, sort calculations, and expressions" do
    load_score!()
    save!(%{id: 21, points: 3})
    save!(%{id: 22, points: 4})
    high = save!(%{id: 23, points: 10})

    resource = SparkExamples.Expression.Score
    query = Ash.Query.for_read(resource, :qualified, %{minimum: 3})
    assert Enum.map(Ash.read!(query), & &1.id) == [23, 21]

    assert %{qualified_points: 11, qualified_nested: 12} =
             Ash.load!(high, [:qualified_points, :qualified_nested])
  end

  test "malformed branches report the Spark file" do
    source = String.replace(@source, "true ->", "true")

    error =
      assert_raise CompileError, ~r/expected '->' after the cond condition/, fn ->
        Ash.SparkFile.compile!([{"score.spark", source}])
      end

    assert error.file == "score.spark"
  end

  def increment(number), do: number + 1
  def threshold, do: 10
  def boost(amount, points), do: points + amount

  defp load_score! do
    bindings = %{
      "scores:increment" => &__MODULE__.increment/1,
      "scores:boost" => {__MODULE__, :boost, [5]},
      "scores:threshold" => &__MODULE__.threshold/0,
      "scores:offset" => 4,
      "scores:key" => :offset,
      "scores:settled_on" => "2026-12-04",
      "scores:fraction" => Decimal.from_float(0.25)
    }

    modules =
      [{"score.spark", @source}]
      |> Ash.SparkFile.compile!(bindings: bindings)
      |> Code.compile_string("generated_score.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)
  end

  defp save!(params) do
    SparkExamples.Expression.Score
    |> Ash.Changeset.for_create(:save, params)
    |> Ash.create!(return_skipped_upsert?: true)
  end
end
