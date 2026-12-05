# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.LiteralTest do
  use ExUnit.Case, async: false

  import Ash.Expr, only: [expr: 1]

  test "typed literals survive Ash action defaults, constraints and expressions" do
    fixture = Path.join([__DIR__, "fixtures", "typed_literals.spark"])

    modules =
      [{fixture, File.read!(fixture)}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_literals.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    assert %{allow_nil?: false, description: "The label displayed for this tag."} =
             Ash.TypedStruct.Info.field(SparkExamples.Literals.Tag, :name)

    resource = SparkExamples.Literals.Entry
    changeset = Ash.Changeset.for_create(resource, :create, %{})
    assert changeset.context["source-key"] == "typed literals"
    assert changeset.context[:"source-key"] == :native

    assert {:error, %Ash.Error.Invalid{}} = Ash.create(resource, %{balance: "-1.00"})
    assert {:error, %Ash.Error.Invalid{}} = Ash.create(resource, %{path: "/root/wrong"})
    assert {:ok, %{path: "/ROOT/23"}} = Ash.create(resource, %{path: "/ROOT/23"})

    assert {:error, %Ash.Error.Invalid{}} =
             Ash.create(resource, %{checkpoints: [{"draft", nil}]})

    assert {:ok, %{checkpoints: [{"reviewed", 2}]}} =
             Ash.create(resource, %{checkpoints: [{"reviewed", "2"}]})

    record =
      resource
      |> Ash.create!(%{})
      |> Ash.load!([
        :total,
        :on_time,
        :within_cutoff,
        :external_id,
        :reverse_delta,
        :canonical_id,
        :rounded,
        :remaining,
        :nonstandard_capacity,
        :matches_magic,
        :matches_bit_header,
        :multipart_binary,
        :character_math,
        :character_template,
        :field_template,
        :native_template,
        :empty_binary,
        :marker_pattern,
        :marker_label,
        :snapshot,
        :empty_snapshot,
        :snapshot_shapes,
        :enabled_flag,
        :vocabulary_match,
        :message,
        :labeled,
        :literal_state,
        :module_state,
        :tomorrow,
        :native_tag,
        :raw_text,
        :escaped_text,
        :chars,
        :raw_chars,
        :here_text,
        :alternate_words,
        :nested_text,
        :word_strings,
        :word_raw,
        :word_chars,
        :ci_lower,
        :ci_constructor,
        :ci_native,
        :empty_native,
        :ci_raw,
        :ci_label,
        :ci_paired,
        :ci_escape,
        :ci_heredoc,
        :ci_multiline,
        :ci_nested,
        :alternate_tag
      ])

    assert record.expires == ~D[2026-12-04]
    assert record.imported_date == ~D[2026-12-06]
    assert record.opens_at == ~T[08:30:00]
    assert record.closes_at == ~N[2026-12-04 17:30:00]
    assert record.stamped_at == ~U[2026-12-04 11:05:09.123456Z]
    assert record.published_at == ~U[2026-12-04 08:30:00Z]
    assert record.assembled_at == record.published_at
    assert Ash.CiString.value(record.title) == "FØØ"
    assert record.native_title == record.title
    assert record.ci_lower == expr(~i"Føø"l)
    assert record.ci_constructor == expr(~i"Føø"u)
    assert record.ci_native == Ash.CiString.new("Føø", :upper)
    assert record.empty_native
    assert record.ci_raw == expr(~i"a\nb\"c")
    assert record.ci_paired == expr(~i{é\}cho}l)
    assert record.ci_escape == expr(~i/MiXeD\n/u)

    assert record.ci_heredoc ==
             expr(~i"""
             FoO "quoted"
               second line
             """l)

    assert record.ci_multiline == Ash.CiString.new("\nMiXeD\n", :upper)
    assert record.ci_nested == "}#FØØ"
    assert record.ci_label == "}#FØØ"
    assert record.delay == Duration.new!(day: 1, microsecond: {1000, 6})
    assert record.tomorrow == ~D[2026-12-05]
    assert record.tag == %{__struct__: SparkExamples.Literals.Tag, name: "base"}
    assert record.raw_text == ~S|Use "#{name}" and \n literally|
    assert record.escaped_text == ~s<First\nSecond>
    assert record.chars == ~c[é\t]
    assert record.raw_chars == ~C{é\t}
    assert record.here_text == "first\n  second\n"
    assert record.alternate_words == ~w"ready pending"a
    assert record.nested_text == ~S|keep # this} and "quotes"|
    assert record.word_strings == expr(~w(left\sright escaped\)delimiter))
    assert record.word_raw == expr(~W{raw\sword unmatched[})
    assert record.word_chars == expr(~w[a b]c)
    assert record.native_tag == %{__struct__: SparkExamples.Literals.Tag, name: "native"}
    assert record.alternate_tag == %{__struct__: SparkExamples.Literals.Tag, name: "derived"}
    assert Decimal.equal?(record.balance, Decimal.new("10.10"))
    assert Decimal.equal?(record.total, Decimal.new("10.30"))
    assert record.on_time
    assert record.within_cutoff

    assert %Ash.Range{
             lower: ~D[2026-12-01],
             upper: ~D[2026-12-05],
             bounds: :"[)"
           } = record.valid_dates

    assert %Ash.Range{lower: 10, upper: 20, bounds: :"[)"} = record.limited_window
    assert Ash.Range.empty?(record.empty_window)
    assert record.magic == <<0, 255, 65>>
    assert record.native_magic == record.magic
    assert record.character == ?名
    assert record.negative_character == -?A
    assert record.character_packet == <<?#, ?\n, ?名::utf8, ?😀::utf8>>
    assert record.character_math == ?A + ?\t
    assert record.character_template == Integer.to_string(?} + ?#)
    assert record.field_template == "true"
    assert record.native_template == "Enabled: true; yes"
    assert record.matches_magic
    assert record.bit_header == <<1::1, 2::size(2)>>
    assert record.matches_bit_header

    assert record.multipart_binary ==
             <<0x1234::little-16, 0xE9::utf16-little, -2::signed-size(8), "end">>

    assert record.empty_binary == <<>>
    assert Regex.match?(record.marker_pattern, "#}/É")
    refute Regex.match?(record.marker_pattern, "#}/123")
    assert record.marker_label == "marker"
    assert record.snapshot == {~D[2026-12-04], true, <<0, 255, 65>>}
    assert record.empty_snapshot == {}
    assert record.snapshot_shapes == {{}, {true}, {~D[2026-12-04], <<0, 255, 65>>}}
    assert record.enabled_flag
    assert record.vocabulary_match
    assert record.notes == "Draft # content\nPath C:\\scratch and \"quotes\".\n"
    assert record.message == "First line\nSecond line"
    assert record.labeled == %{"display-name": "Spark", flag: true}

    with_context = Ash.load!(record, :context_range, context: %{context: %{range: 42}})
    assert with_context.context_range == 42
    assert record.literal_state == :archived
    assert record.module_state == :draft
    actor = %{"state" => :draft, state: :reviewed, profile: %{state: :archived}}

    assert %{actor_state: :reviewed, actor_string_state: :draft, actor_word_path: :archived} =
             Ash.load!(record, [:actor_state, :actor_string_state, :actor_word_path],
               actor: actor
             )

    assert record.checkpoints == [{"draft", 1}]
    assert record.external_id == " AbC "
    assert record.reverse_delta == -2
    assert record.extra["external-id"] == "string key"
    assert record.canonical_id == "abc"
    assert_in_delta record.rounded, 0.025, 0.00001
    assert record.capacity == 1_000_000
    assert record.offset == -47
    assert record.remaining == 999_984
    assert record.nonstandard_capacity
    assert record.extra[-1] == "negative"
    assert record.extra[~D[2026-12-04]] == "scheduled"
    assert record.extra.mode == [:"with space", :*, :"app.mode"]
    assert record.extra["read"] == [1, :range]
    assert record.extra.range == 42
    assert record.extra["delete"] == -1
    assert record.extra.action == :destroy
    assert record.extra.pair == {true, %URI{scheme: "https"}}
  end

  test "multiline strings keep subsequent diagnostics on their source line" do
    for newline <- ["\n", "\r\n", "\r"] do
      source =
        Enum.join(
          [
            "spark 1",
            "resource Example.Broken do",
            "domain Example",
            "resource do description \"\"\"line one",
            "line two\"\"\" end",
            "unknown_section do end",
            "end"
          ],
          newline
        )

      error =
        assert_raise CompileError, ~r/unknown resource section 'unknown_section'/, fn ->
          Ash.SparkFile.compile!([{"description.spark", source}])
        end

      assert error.file == "description.spark"
      assert error.line == 6
    end
  end

  test "an unclosed multiline string reports the opening delimiter" do
    source = "spark 1\nresource Example.Broken {\ndescription \"\"\"unfinished\nmore text"

    error =
      assert_raise CompileError, ~r/unclosed multiline string/, fn ->
        Ash.SparkFile.compile!([{"description.spark", source}])
      end

    assert error.file == "description.spark"
    assert error.line == 3
  end

  test "malformed numeric literals report their Spark source" do
    for number <- ["1__000", "0b102", "0x_FF", "0o8", "2.5__0", "2e__4"] do
      source = """
      spark 1
      resource Example.Numbers {
          domain Example
          attributes {
              attribute count, integer, default: #{number}
          }
      }
      """

      error =
        assert_raise CompileError, ~r/unexpected token/, fn ->
          Ash.SparkFile.compile!([{"numbers.spark", source}])
        end

      assert error.file == "numbers.spark"
      assert error.line == 5
      assert error.description =~ inspect(number)
    end
  end

  test "invalid declarative literals report their Spark source" do
    source = """
    spark 1
    resource Example.Entry do
        domain Example
        attributes do
            attribute due, date, default: date("2026-02-30")
        end
    end
    """

    error =
      assert_raise CompileError, ~r/invalid date literal: :invalid_date/, fn ->
        Ash.SparkFile.compile!([{"literals.spark", source}])
      end

    assert error.file == "literals.spark"
    assert error.line == 5
  end

  test "singleton tuple defaults keep their native values in do/end declarations" do
    source = """
    spark 1
    resource SparkExamples.Literals.SingletonDefaults do
      storage embedded

      actions do end
      attributes do timestamps() end

      attributes do
        attribute :status, :term do
          default {:draft}
        end
        attribute :number, :term do
          default {7}
        end
        attribute :tag, :term do
          default {"sample"}
        end
        attribute :missing, :term do
          default {nil}
        end
        attribute :items, :term do
          default {[1]}
        end
        attribute :module, :term do
          default {__MODULE__}
        end
        attribute :amount, :term do
          default {Decimal.new("1.23")}
        end
        attribute :empty, :term do
          default ()
        end
      end
    end
    """

    modules =
      [{"singleton_defaults.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_singleton_defaults.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    resource = SparkExamples.Literals.SingletonDefaults

    for {name, value} <- [
          status: {:draft},
          number: {7},
          tag: {"sample"},
          missing: {nil},
          items: {[1]},
          module: {resource},
          amount: {Decimal.new("1.23")},
          empty: {}
        ] do
      assert Ash.Resource.Info.attribute(resource, name).default == value
    end

    assert Ash.Resource.Info.attribute(resource, :inserted_at)
    assert Ash.Resource.Info.attribute(resource, :updated_at)
  end

  test "quoted symbols and keyword keys stay atoms in Ash resources" do
    source = ~S"""
    spark 1
    resource SparkExamples.Literals.SingleQuotedSymbols do
        domain SparkExamples.Literals.SingleQuoted
        storage ets
        actions do defaults [:read, :create] end
        attributes do
            uuid_primary_key :id
            attribute :'review-state', :atom, default: :'ready-for-review'
            attribute :metadata, :map, default: %{"review-state" => false, "review-state": true}
            attribute :keywords, :term, default: ["review-state": :ready]
            attribute :public_title, :string, "public?": true, constraints: ["min_length": 1]
            attribute :escaped, :atom, default: :'it\'s ready'
        end
        calculations do
            calculate :'review-count', :integer, expr(3 * arg(:factor)) do
                argument :factor, :integer
            end
            calculate :alias_count, :integer, expr(call(:'review-count', "factor": 2))
            calculate :map_value, :boolean, expr(%{"review-state": true}[:'review-state'])
            calculate :string_map_value, :boolean, expr(%{"review-state" => false}["review-state"])
        end
    end
    """

    modules =
      [{"single_quoted_symbols.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_single_quoted_symbols.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    resource = SparkExamples.Literals.SingleQuotedSymbols
    assert Ash.Resource.Info.attribute(resource, :"review-state").default == :"ready-for-review"

    assert Ash.Resource.Info.attribute(resource, :metadata).default == %{
             "review-state" => false,
             "review-state": true
           }

    assert Ash.Resource.Info.attribute(resource, :keywords).default == ["review-state": :ready]
    assert Ash.Resource.Info.attribute(resource, :escaped).default == :"it's ready"
    assert Ash.Resource.Info.attribute(resource, :public_title).public?

    assert %{alias_count: 6, map_value: true, string_map_value: false} =
             resource |> Ash.create!() |> Ash.load!([:alias_count, :map_value, :string_map_value])
  end

  test "native single-quoted charlists work as defaults and expression values" do
    source = ~S"""
    spark 1
    resource SparkExamples.Literals.QuotedCharlists do
        storage embedded
        attributes do
            attribute :letters, :term, default: 'café\n'
            attribute :heredoc, :term, default: '''
                words do end
                '''
        end
        calculations do
            calculate :escaped, :term, expr('it\'s # end')
            calculate :size, :integer, expr(length('É#}'))
            calculate :template, :string, expr(f"size: #{length('É#}')}")
        end
    end
    """

    modules =
      [{"quoted_charlists.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_quoted_charlists.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    resource = SparkExamples.Literals.QuotedCharlists
    assert Ash.Resource.Info.attribute(resource, :letters).default == ~c"café\n"
    assert Ash.Resource.Info.attribute(resource, :heredoc).default == ~c"words do end\n"
    assert Ash.calculate!(resource, :escaped) == ~c"it's # end"
    assert Ash.calculate!(resource, :size) == 3
    assert Ash.calculate!(resource, :template) == "size: 3"
  end

  test "native double-quoted heredocs match Ash descriptions and expression values" do
    source = ~S'''
    spark 1
    resource SparkExamples.Literals.Heredocs do
      storage embedded

      resource do
        description """
            First \x6cine
              detail
            Literal \#{placeholder}.
            Tokens `"""` and do end.
            """
      end

      attributes do
        attribute :raw, :string, default: """Verbatim \n
          continuation"""
      end

      calculations do
        calculate :label, :string, expr("""
            Field with é
            """)
        calculate :native_template, :string, expr("""
            Start #{1 + 1}
              detail #{string_trim("""
                  nested #{3}
                  """)}
            Literal \#{placeholder}.
            """)
        calculate :template, :string, expr(f"#{string_trim("""
            do end
            """)}")
      end
    end
    '''

    modules =
      [{"heredocs.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_heredocs.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    resource = SparkExamples.Literals.Heredocs

    assert Ash.Resource.Info.description(resource) ==
             "First line\n  detail\nLiteral \#{placeholder}.\nTokens `\"\"\"` and do end.\n"

    assert Ash.Resource.Info.attribute(resource, :raw).default ==
             "Verbatim \\n\n      continuation"

    assert Ash.calculate!(resource, :label) == "Field with é\n"
    assert Ash.calculate!(resource, :template) == "do end"

    assert Ash.calculate!(resource, :native_template) ==
             "Start 2\n  detail nested 3\nLiteral \#{placeholder}.\n"
  end

  test "ordinary string escapes reach native Ash defaults, names, and map keys" do
    source = ~S"""
    spark 1
    resource SparkExamples.Literals.EscapedStrings do
      storage embedded
      attributes do
        attribute :"r\x65view", :string, "allow_n\u{69}l?": false, default: "draft\sstate"
        attribute :metadata, :map, default: %{"first\u{2d}key" => "\x41", "second\x2dkey": "\u{1F600}"}
        attribute :bytes, :binary, default: "\xFF"
      end
      calculations do
        calculate :caption, :string, expr(f"\x41 #{review}")
        calculate :literal, :string, expr("literal \#{text}")
      end
    end
    """

    modules =
      [{"escaped_strings.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_escaped_strings.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    resource = SparkExamples.Literals.EscapedStrings

    assert %{allow_nil?: false, default: "draft state"} =
             Ash.Resource.Info.attribute(resource, :review)

    assert %{default: %{"first-key" => "A", "second-key": "😀"}} =
             Ash.Resource.Info.attribute(resource, :metadata)

    record = Ash.create!(resource)
    assert record.bytes == <<255>>
    assert Ash.calculate!(record, :caption) == "A draft state"
    assert Ash.calculate!(resource, :literal) == ~S|literal #{text}|
  end

  test "a multiline double-quoted string preserves positions after the closing quote" do
    source = ~S"""
    spark 1
    resource Example.Strings do
      storage embedded
      resource do
        description "first line
        second line"
      end
      attributes do
        invalid_attribute :name, :string
      end
    end
    """

    assert [%{line: 9, column: 4, message: message}] =
             Ash.SparkFile.Diagnostics.check([{"positions.spark", source}])

    assert message =~ "invalid_attribute"
  end

  test "native string heredocs report dynamic text and missing closing delimiters" do
    prefix = ~S'''
    spark 1
    resource Broken do
      storage embedded
      resource do
        description """
    '''

    dynamic = prefix <> ~S(      #{unknown}) <> "\n      \"\"\"\n  end\nend\n"
    unclosed = prefix <> ~S(      Not a closing delimiter """) <> "\n  end\nend\n"

    assert [
             %{
               line: 5,
               column: 16,
               end_column: 19,
               message: "string heredocs require static text"
             }
           ] =
             Ash.SparkFile.Diagnostics.check([{"dynamic_heredoc.spark", dynamic}])

    assert [%{line: 5, column: 16, end_column: 19, message: "unclosed multiline string"}] =
             Ash.SparkFile.Diagnostics.check([{"unclosed_heredoc.spark", unclosed}])
  end

  test "single-quoted charlists diagnose interpolation at its source" do
    source = ~S"""
    spark 1
    resource Example.QuotedCharlists do
        storage embedded
        attributes do
            attribute :letters, :term, default: 'hey #{name}'
        end
    end
    """

    assert [
             %{
               line: 5,
               column: 44,
               end_column: 57,
               message: "charlist literals require static text"
             }
           ] = Ash.SparkFile.Diagnostics.check([{"quoted_charlists.spark", source}])
  end

  test "integer range defaults and pinned filters preserve native Ash behavior" do
    source = """
    spark 1
    resource SparkExamples.Literals.IntegerRanges do
        storage ets
        domain SparkExamples.Literals.RangeBlog
        attributes do
            uuid_primary_key :id
            attribute :rank, :integer
            attribute :ranks, :term, default: -0x3..5//2
            attribute :countdown, :term, default: 3..1
        end
        calculations do
            calculate :total, :integer, expr(lazy({Enum, :sum, [1..9//2]}))
        end
        actions do
            defaults [:read, create: [:rank]]
            read :eligible do
                filter expr(rank in ^(
                    1..9//2
                ))
            end
        end
    end
    """

    modules =
      [{"integer_ranges.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_integer_ranges.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    resource = SparkExamples.Literals.IntegerRanges
    first = Ash.create!(resource, %{rank: 3})
    Ash.create!(resource, %{rank: 4})

    assert first.ranks == -3..5//2
    assert first.countdown == Range.new(3, 1, -1)
    assert Ash.calculate!(resource, :total) == 25
    assert Enum.map(Ash.read!(resource, action: :eligible), & &1.id) == [first.id]
  end

  test "invalid integer ranges report the Spark declaration" do
    for {literal, description} <- [
          {"1..5//0", "a range step cannot be zero"},
          {"1.5..5", "expected an integer in the range literal"},
          {"1..5//word", "expected an integer in the range literal"}
        ] do
      source = """
      spark 1
      resource Example.Ranges do
          storage embedded
          attributes do
              attribute :ranks, :term, default: #{literal}
          end
      end
      """

      assert [%{line: 5, severity: :error, message: ^description}] =
               Ash.SparkFile.Diagnostics.check([{"invalid_range.spark", source}])
    end
  end

  test "native temporal delimiters survive defaults and Ash expression evaluation" do
    literals = [
      {~S|~D"2026-12-04"|, ~D[2026-12-04]},
      {~S|~D'2026-12-04'|, ~D[2026-12-04]},
      {~S|~D/2026-12-04/|, ~D[2026-12-04]},
      {~S|~D(2026-12-04)|, ~D[2026-12-04]},
      {~S|~D[2026-12-04]|, ~D[2026-12-04]},
      {~S|~T<08:30:00.123>|, ~T[08:30:00.123]},
      {~S|~N{2026-12-04 17:30:00 Calendar.ISO}|, ~N[2026-12-04 17:30:00]},
      {~S/~U|2026-12-04 08:30:00Z|/, ~U[2026-12-04 08:30:00Z]}
    ]

    fields =
      literals
      |> Enum.with_index()
      |> Enum.map_join("\n", fn {{literal, _expected}, index} ->
        "attribute :time_#{index}, :term, default: #{literal}"
      end)

    calculations =
      literals
      |> Enum.with_index()
      |> Enum.map_join("\n", fn {{literal, _expected}, index} ->
        "calculate :calc_#{index}, :term, expr(#{literal})"
      end)

    source = """
    spark 1
    resource SparkExamples.Literals.TemporalDelimiters do
        storage embedded
        attributes do
            #{fields}
        end
        calculations do
            #{calculations}
            calculate :wrapped, :string, expr(f"Date \#{~D{2026-12-04}}")
        end
    end
    """

    modules =
      [{"temporal_delimiters.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_temporal_delimiters.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    resource = SparkExamples.Literals.TemporalDelimiters

    Enum.with_index(literals, fn {_literal, expected}, index ->
      attribute = String.to_existing_atom("time_#{index}")
      calculation = String.to_existing_atom("calc_#{index}")

      assert Ash.Resource.Info.attribute(resource, attribute).default == expected
      assert Ash.calculate!(resource, calculation) == expected
    end)

    assert Ash.calculate!(resource, :wrapped) == "Date 2026-12-04"
  end

  test "invalid temporal sigils report their source line" do
    for {literal, description} <- [
          {"~D[2026-02-30]", "invalid date literal: :invalid_date"},
          {"~U[2026-12-04 11:30:00+03:00]", "invalid utc_datetime literal: :non_utc_offset"},
          {"~T[08:30:00", "unclosed time literal; expected ']'"},
          {"~T|08:30:00", "unclosed time literal; expected '|'"},
          {"~T<08:30:00>f", "time literals do not accept modifiers"}
        ] do
      source = """
      spark 1
      resource Example.Literal do
          domain nil
          calculations do
              calculate :literal, :term, expr(
                  #{literal}
              )
          end
      end
      """

      assert [%{file: "literal.spark", line: 6, severity: :error, message: ^description}] =
               Ash.SparkFile.Diagnostics.check([{"literal.spark", source}])
    end
  end

  test "native regex delimiters and multiline patterns survive Ash action argument defaults" do
    patterns = [
      {~S'~r"^/posts/[^/]+$"i', ~r"^/posts/[^/]+$"i},
      {~S|~r'^/posts/#tag$'|, ~r'^/posts/#tag$'},
      {~S/~r|a\|b|/, ~r|a\|b|},
      {~S|~r(^/posts/#tag$)|, ~r(^/posts/#tag$)},
      {~S|~r[^a\]b$]|, ~r[^a\]b$]},
      {~S|~r{^a\}b$}|, ~r{^a\}b$}},
      {~S|~r<^/posts/#tag$>|, ~r<^/posts/#tag$>},
      {"~r//", ~r//},
      {~S|~r/^a\\/|, ~r/^a\\/},
      {"~r/^first\nsecond$/", Regex.compile!("^first\nsecond$")},
      {"~r/^first\\\nsecond$/", ~r/^firstsecond$/},
      {"~r\"\"\"\n    ^first$\n    \"\"\"i", Regex.compile!("^first$\n", "i")},
      {"~r'''\n    ^first$\n    '''x", Regex.compile!("^first$\n", "x")},
      {~S|~R/^#{token}$/i|, Regex.compile!(~S|^#{token}$|, "i")},
      {~S|~R{a\}b}|, Regex.compile!("a}b")},
      {"~R/^first\\\nsecond$/", Regex.compile!("^first\\\nsecond$")},
      {"~R\"\"\"\n    ^raw$\n    \"\"\"m", Regex.compile!("^raw$\n", "m")},
      {~S|Regex.compile!("^draft$")|, Regex.compile!("^draft$")},
      {~S|Regex.compile!("^draft$", "i")|, Regex.compile!("^draft$", "i")},
      {~S|Regex.compile!("^draft$", [:caseless, {:newline, :anycrlf}])|,
       Regex.compile!("^draft$", [:caseless, {:newline, :anycrlf}])},
      {~S|Regex.compile!("^draft$", [:caseless, newline: :anycrlf])|,
       Regex.compile!("^draft$", [:caseless, newline: :anycrlf])},
      {~S|Regex.compile!("^draft$", newline: :anycrlf)|,
       Regex.compile!("^draft$", newline: :anycrlf)}
    ]

    defaults =
      patterns
      |> Enum.with_index()
      |> Enum.map_join("\n", fn {{literal, _expected}, index} ->
        "argument :pattern_#{index}, :term, default: #{literal}"
      end)

    source = """
    spark 1
    resource SparkExamples.Literals.RegexDelimiters do
        storage embedded
        actions do
            action :probe, :term do
                #{defaults}
                run implementation(regex_probe)
            end
        end
    end
    """

    modules =
      [{"regex_delimiters.spark", source}]
      |> Ash.SparkFile.compile!(bindings: %{"regex_probe" => &__MODULE__.regex_probe/2})
      |> Code.compile_string("generated_regex_delimiters.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    action = Ash.Resource.Info.action(SparkExamples.Literals.RegexDelimiters, :probe)

    assert length(action.arguments) == length(patterns)

    for {argument, {_literal, expected}} <- Enum.zip(action.arguments, patterns) do
      assert Regex.source(argument.default) == Regex.source(expected)
      assert Regex.opts(argument.default) == Regex.opts(expected)
    end
  end

  def regex_probe(_, _), do: {:ok, nil}

  test "static native regex constructors and raw sigils run in Ash validations" do
    source = ~S"""
    spark 1
    resource SparkExamples.Literals.ValidationRegex do
      storage embedded

      attributes do
        attribute :title, :string
        attribute :tag, :string
      end

      actions do
        defaults [:read]
        create :submit do
          accept [:title, :tag]
          validate match(:title, Regex.compile!("^draft$", [:caseless]))
          validate match(:tag, ~R/^#{tag}$/i)
        end
      end
    end
    """

    modules =
      [{"validation_regex.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_validation_regex.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    resource = SparkExamples.Literals.ValidationRegex
    assert {:ok, _} = Ash.create(resource, %{title: "DRAFT", tag: ~S|#{TAG}|}, action: :submit)

    assert {:error, %Ash.Error.Invalid{}} =
             Ash.create(resource, %{title: "draft", tag: "TAG"}, action: :submit)

    assert {:error, %Ash.Error.Invalid{}} =
             Ash.create(resource, %{title: "published", tag: ~S|#{tag}|}, action: :submit)
  end

  test "invalid static regex literals report their source line" do
    for {literal, error} <- [
          {"~r/[a/", "invalid regex literal"},
          {"~r/abc/q", "invalid regex literal"},
          {"~r/abc/1", "invalid regex literal"},
          {~S(~r/abc#{value}/), "regex literals require a static pattern"},
          {"~r/abc", "unclosed regex literal"},
          {"~r<abc", "unclosed regex literal; expected '>'"},
          {~S|~r"abc#{value}"|, "regex literals require a static pattern"},
          {"~R/abc", "unclosed regex literal"},
          {"~R/abc/q", "invalid regex literal"},
          {~S|Regex.compile!("abc", opts())|, "invalid Regex.compile! literal"},
          {~S|Regex.compile!("abc", [:not_a_regex_option])|, "invalid Regex.compile! literal"}
        ] do
      source = """
      spark 1
      resource Example.Regex do
          domain nil
          attributes do
              attribute :source, :term,
                  default: #{literal}
          end
      end
      """

      line = if String.starts_with?(literal, "Regex.compile!"), do: 5, else: 6

      assert [%{file: "regex.spark", line: ^line, severity: :error, message: message}] =
               Ash.SparkFile.Diagnostics.check([{"regex.spark", source}])

      assert message =~ error
    end
  end

  test "case-insensitive literal errors preserve their source range" do
    for {literal, message} <- [
          {~S|~i"#{foo}"|, "case-insensitive string literals require static text"},
          {~S/~i|#{foo}|/, "case-insensitive string literals require static text"},
          {~S|~i"unfinished|, "unclosed case-insensitive string"}
        ] do
      source = """
      spark 1
      resource Example.Literal do
          domain nil
          attributes do
              attribute :label, :ci_string,
                  default: #{literal}
          end
      end
      """

      end_column = 21 + String.length(literal)

      assert [
               %{
                 file: "ci_string.spark",
                 line: 6,
                 column: 21,
                 end_column: ^end_column,
                 severity: :error,
                 message: ^message
               }
             ] = Ash.SparkFile.Diagnostics.check([{"ci_string.spark", source}])
    end
  end

  test "an unfinished character literal points to the question mark" do
    source = "spark 1\nresource Example.Character do\n    default ?"

    assert [%{line: 3, column: 12, end_column: 13, message: "expected a character after '?'"}] =
             Ash.SparkFile.Diagnostics.check([{"character.spark", source}])
  end

  test "text sigils diagnose dynamic content, modifiers and missing closers" do
    for {literal, message} <- [
          {~S|~s"hello #{name}"|, "string literals require static text"},
          {~S|~c[hello #{name}]|, "charlist literals require static text"},
          {"~S{path}u", "string literals do not accept modifiers"},
          {"~C<end", "unclosed charlist literal; expected '>'"}
        ] do
      source = """
      spark 1
      resource Example.TextSigil do
          domain nil
          attributes do
              attribute :value, :term, default: #{literal}
          end
      end
      """

      assert [%{line: 5, severity: :error, message: ^message}] =
               Ash.SparkFile.Diagnostics.check([{"text_sigil.spark", source}])
    end
  end

  test "word-list modifiers, dynamic interpolation, and closers report source errors" do
    for {literal, message} <- [
          {"~w[one two]as", "expected word list modifier a, s, or c"},
          {~S|~w(one #{variable})a|, "word lists require static text"},
          {"~w{one two", "unclosed word list; expected '}'"}
        ] do
      source = """
      spark 1
      resource Example.Literal do
          domain nil
          actions do
              create :publish do
                  accept #{literal}
              end
          end
      end
      """

      assert [%{file: "words.spark", line: 6, severity: :error, message: ^message}] =
               Ash.SparkFile.Diagnostics.check([{"words.spark", source}])
    end
  end

  test "bitstring syntax errors point to the invalid segment or delimiter" do
    for {literal, message} <- [
          {"<<external_value>>", "expected a static number or string in the bitstring"},
          {"<<1::size(external_width)>>", "expected a non-negative integer bitstring size"},
          {"<<1::custom>>", "expected a bitstring type, size, or modifier"},
          {"<<1 2>>", "expected ',' or '>>' after the bitstring segment"}
        ] do
      source = """
      spark 1
      resource Example.Binary do
          domain nil
          attributes do
              attribute :value, :term, default: #{literal}
          end
      end
      """

      assert [%{line: 5, severity: :error, message: ^message}] =
               Ash.SparkFile.Diagnostics.check([{"bitstring.spark", source}])
    end

    assert [%{line: 3, message: "expected '>>' to close the bitstring"}] =
             Ash.SparkFile.Diagnostics.check([
               {"bitstring.spark", "spark 1\nresource Example.Binary do\n  description <<1"}
             ])
  end

  test "invalid range bounds report their Spark source" do
    source = """
    spark 1
    resource Example.Range do
        domain Example
        attributes do
            attribute window, range, default: range(1, 10, bounds: "invalid")
        end
    end
    """

    error =
      assert_raise CompileError, ~r/invalid range literal: invalid bounds/, fn ->
        Ash.SparkFile.compile!([{"range.spark", source}])
      end

    assert error.file == "range.spark"
    assert error.line == 5
  end

  test "named range limits identify the invalid endpoint" do
    for {bounds, description} <- [
          {":end, nil", ":end cannot be the lower bound"},
          {"nil, :start", ":start cannot be the upper bound"}
        ] do
      source = """
      spark 1
      resource Example.Range do
          domain Example
          attributes do
              attribute window, range, default: range(#{bounds})
          end
      end
      """

      error =
        assert_raise CompileError, fn ->
          Ash.SparkFile.compile!([{"range_limits.spark", source}])
        end

      assert error.description == "invalid range literal: #{description}"
      assert error.file == "range_limits.spark"
      assert error.line == 5
    end
  end

  test "a byte outside the unsigned byte range reports its Spark source" do
    source = """
    spark 1
    resource Example.Binary do
        domain Example
        attributes do
            attribute invalid, binary, default: bytes(0, 256)
        end
    end
    """

    error =
      assert_raise CompileError,
                   ~r/invalid bytes literal: expected integer bytes from 0 to 255/,
                   fn ->
                     Ash.SparkFile.compile!([{"bytes.spark", source}])
                   end

    assert error.file == "bytes.spark"
    assert error.line == 5
  end
end
