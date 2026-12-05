# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.OperatorParityTest do
  use ExUnit.Case, async: true
  alias Ash.SparkFile.{Expression, Parser}

  test "qualified pins still require a supported constructor or template helper" do
    error = assert_raise CompileError, fn -> emit(~S|^String.upcase("draft")|) end
    assert error.file == "operators.spark"
    assert error.line == 1

    assert error.description =~
             "expected a static literal, Ash template call, named implementation, or supported Ash.Query builder after '^'"

    source = """
    spark 1
    alias String, as: S
    resource Example.Entry do
      storage embedded
      calculations do
        calculate :label, :string, expr(^S.upcase("draft"))
      end
    end
    """

    assert [%{line: 6, message: message}] =
             Ash.SparkFile.Diagnostics.check([{"aliased_pin.spark", source}])

    assert message =~ "expected a static literal, Ash template call, named implementation"
  end

  test "Ash expression helpers respect a locally shadowed module name" do
    source = """
    spark 1
    alias URI, as: Ash
    resource Example.Entry do
      storage embedded
      calculations do
        calculate :label, :string, expr(^Ash.Expr.arg(:label))
      end
    end
    """

    assert [%{line: 6, message: message}] =
             Ash.SparkFile.Diagnostics.check([{"shadowed_helper.spark", source}])

    assert message =~ "expected a static literal, Ash template call, named implementation"
  end

  test "unparenthesized operator trees match native Ash expression syntax" do
    for source <- [
          "a == b < c",
          "a + b in c",
          "a < b not in c",
          "a not in b + c and d",
          "a <> b + c",
          "a + b <> c",
          "a <> b <> c",
          "a or b || c",
          "a and b && c",
          "not a == b",
          "(not a) in b"
        ] do
      generated = source |> emit() |> Macro.to_string() |> Code.string_to_quoted!()
      native = Code.string_to_quoted!(source)
      assert without_metadata(generated) == without_metadata(native), source
    end
  end

  test "bracket access preserves native syntax after rendering" do
    for source <- [
          ~s|metadata[:account]["id"]|,
          ~s|metadata[[:account, "id"]]|,
          ~s|parent(metadata)[:account][
      "id"]|,
          ~s|%{account: %{id: 42}}[:account]["id"]|
        ] do
      assert_rendered_parity(source)
    end
  end

  test "integer range operators group and render like native syntax" do
    for source <- [
          "a in b..c",
          "a + 1..b",
          "a <> b..c",
          "a..b <> c",
          "a..b..c",
          "a..b//c..d",
          "a..b..c//d",
          "a..b//c in d",
          "a..b//c <> d",
          "^1..5",
          "a + 1..b//c * d"
        ] do
      assert_rendered_parity(source)
    end

    assert evaluate(emit("3 in ^(1..9//2)")) == true
    assert evaluate(emit("4 in ^(1..9//2)")) == false
  end

  test "pairs of infix operators preserve native precedence after rendering" do
    operators =
      Enum.map(Ash.Expr.operator_symbols(), &Atom.to_string/1) ++ ["not in", "and", "or"]

    for first <- operators, second <- operators, prefix <- ["", "not "] do
      source = prefix <> "a #{first} b #{second} c"
      assert_rendered_parity(source)
    end
  end

  test "every Ash infix operator lowers and has an editor scope" do
    grammar = Path.expand("../../tools/spark-vscode/syntaxes/ash-spark.tmLanguage.json", __DIR__)
    grammar = grammar |> File.read!() |> Jason.decode!()

    operator_patterns =
      for %{"match" => pattern, "name" => "keyword.operator.ash-spark"} <-
            get_in(grammar, ["repository", "tokens", "patterns"]) do
        Regex.compile!(pattern)
      end

    for operator <- Ash.Expr.operator_symbols() ++ [:and, :or] do
      symbol = Atom.to_string(operator)
      source = "left #{symbol} right"

      assert without_metadata(emit(source)) ==
               without_metadata(Code.string_to_quoted!(source)),
             source

      assert Enum.any?(operator_patterns, &(Regex.run(&1, symbol) == [symbol])),
             "Missing editor operator scope for #{symbol}"
    end
  end

  test "binary subtraction and unary negation retain their meaning around literals" do
    for {source, expected} <- [
          {"10 -2", 8},
          {"10-2", 8},
          {"10 - -2", 12},
          {"-(2 + 3)", -5},
          {"10 -0x2", 8}
        ] do
      assert evaluate(emit(source)) == expected, source
    end
  end

  test "predicate fields and bang calls lower like the native forms" do
    assert without_metadata(emit("a!=b")) == without_metadata(Code.string_to_quoted!("a != b"))

    for source <- [
          "enabled?",
          "review.enabled?",
          "required!(title, %{name: :title})",
          "review.required!(title, %{name: :title})",
          "review.\n  enabled?",
          "review.\n  required!(title, %{name: :title})"
        ] do
      generated = source |> emit() |> Macro.to_string() |> Code.string_to_quoted!()
      assert without_metadata(generated) == without_metadata(Code.string_to_quoted!(source))
    end
  end

  test "Ash evaluates Spark pipelines in the same order as their native equivalents" do
    for source <- [
          ~s{"  HeLLo  " |> string_trim() |> string_downcase()},
          ~s{1 + 2 |> type(:string)},
          ~s{"hello" == "HELLO" |> string_downcase()},
          ~s{"HE" <> "LLO" |> string_downcase()}
        ] do
      assert evaluate(emit(source)) == evaluate(Code.string_to_quoted!(source)), source
    end
  end

  test "pipelines pass the value after an explicit call target" do
    for {source, native} <- [
          {~s{"  HeLLo  " |> call(:string_trim) |> call(:string_downcase)},
           ~s{"  HeLLo  " |> string_trim() |> string_downcase()}},
          {"42 |> call(:type, :string)", "type(42, :string)"}
        ] do
      assert evaluate(emit(source)) == evaluate(Code.string_to_quoted!(native)), source
    end
  end

  test "prefix membership negation matches the explicit Ash form" do
    assert evaluate(emit("not 2 in [1, 2]")) ==
             evaluate(Code.string_to_quoted!("not (2 in [1, 2])"))

    assert evaluate(emit("not 3 in [1, 2]")) == true
  end

  test "chained membership and negations carry the same grouping as native Ash" do
    for source <- [
          "a not in b in c",
          "a in b not in c",
          "a not in b not in c",
          "not a in b in c",
          "not not a in b",
          "not a not in b",
          "(not a) not in b",
          "(a not in b) in c",
          "a not in (b in c)",
          "a not in b in c not in d",
          "x + not a in b",
          "a not in b == c"
        ] do
      assert_rendered_parity(source)
    end

    for source <- [
          "true not in [false] in []",
          "(true not in [false]) in []",
          "true not in [false] not in []"
        ] do
      assert evaluate(emit(source)) ==
               evaluate(Code.string_to_quoted!(source, emit_warnings: false))
    end
  end

  test "a pipeline with no call on the right reports the Spark file" do
    error =
      assert_raise CompileError, ~r/expected a function call after '\|>'/, fn ->
        emit("points |> 2")
      end

    assert error.file == "operators.spark"
    assert error.line == 1
  end

  test "templates can interpolate nested strings, maps, and multiline expressions" do
    assert evaluate(emit(~S|f"Value: #{%{score: 2}[:score] + 1}"|)) == "Value: 3"
    assert evaluate(emit(~S|f"#{if(true, do: f"a#{2}", else: "end")}"|)) == "a2"
    assert evaluate(emit(~S|f"literal \#{points} and #{4}"|)) == ~S|literal #{points} and 4|
    assert evaluate(emit(~S|f"backslash \\#{1}"|)) == "backslash \\1"
    assert evaluate(emit(~S|"\#{points}"|)) == ~S|#{points}|
    assert evaluate(emit(~S|"total: #{%{score: 3}[:score]}"|)) == "total: 3"

    source = ~S"""
    f"total: #{
      %{score: 3}[:score] # braces in a comment: }
      + 2
    }"
    """

    assert evaluate(emit(source)) == "total: 5"
  end

  test "double-quoted strings and symbols accept native static escapes" do
    for source <- [
          ~S|"\a\e\s\0"|,
          ~S|"\x41\u{1F600}\u00E9"|,
          ~S|"\xFF"|,
          ~S|"escaped \#{literal}"|,
          ~S|:"ready\x2dfor\u{2D}review"|,
          "\"first\nsecond\"",
          "\"first\\\nsecond\"",
          "\"first\\\r\nsecond\""
        ] do
      assert evaluate(emit(source)) ==
               evaluate(Code.string_to_quoted!(source, emit_warnings: false)),
             source
    end

    assert evaluate(emit(~S|"\uD83D\uDE00"|)) == "😀"
    assert evaluate(emit(~S|"\x41 and \#{ordinary_text}"|)) == ~S|A and #{ordinary_text}|
    assert evaluate(emit(~S|f"\u{1F600} #{4}"|)) == "😀 4"
  end

  test "invalid hexadecimal and Unicode escapes report the Spark literal" do
    for {source, detail} <- [
          {~S|"\xG1"|, "invalid hex escape"},
          {~S|"\u{D800}"|, "invalid or reserved Unicode code point"},
          {~S|:"\xFF"|, "quoted symbols require valid UTF-8"},
          {~S|%{"\xFF": true}|, "quoted option keys require valid UTF-8"}
        ] do
      error = assert_raise CompileError, fn -> emit(source) end
      assert error.file == "operators.spark"
      assert error.line == 1
      assert error.description =~ detail
    end
  end

  test "character literals use native Elixir Unicode and escape values" do
    for source <- [
          "?A",
          "?名",
          "?😀",
          "??",
          "?!",
          "?#",
          "?{",
          "?}",
          "? ",
          "?\n",
          ~S|?\0|,
          ~S|?\a|,
          ~S|?\b|,
          ~S|?\d|,
          ~S|?\e|,
          ~S|?\f|,
          ~S|?\n|,
          ~S|?\r|,
          ~S|?\s|,
          ~S|?\t|,
          ~S|?\v|,
          ~S|?\\|,
          ~S|?\#|,
          ~S|?\é|,
          "-?A",
          "?A + ?\n"
        ] do
      assert evaluate(emit(source)) ==
               evaluate(Code.string_to_quoted!(source, emit_warnings: false)),
             source
    end
  end

  test "invalid interpolation reports its Spark source line" do
    error =
      assert_raise CompileError, ~r/unclosed string template or interpolation/, fn ->
        emit(~S|f"score: #{points"|)
      end

    assert error.file == "operators.spark"
    assert error.line == 1

    source = ~S"""
    f"score: #{
      points, name
    }"
    """

    error =
      assert_raise CompileError, ~r/expected one expression in interpolation/, fn ->
        emit(source)
      end

    assert error.line == 2
  end

  test "conditional expressions accept native Ash if spelling" do
    for source <- [
          "if true do 1 else 2 end",
          "if false do 1 end",
          "if false, do: 1, else: 3",
          "if true, do: 3",
          "if (true or false) and false, do: 1, else: 2",
          "if (false), do: 1, else: 2",
          "if (false or false) do 1 else 2 end",
          "if true,\n  do: 1,\n  else: 2",
          "if false, do: 1,\n  # keep the other branch\n  else: 2"
        ] do
      assert evaluate(emit(source)) == evaluate(Code.string_to_quoted!(source)), source
    end

    for source <- ["if false, else: 3, do: 1", "if(false, else: 3, do: 1)"] do
      assert evaluate(emit(source)) == 3
    end

    assert evaluate(emit("if (true, do: 3)")) == 3

    assert without_metadata(emit("if == :enabled")) ==
             without_metadata(Code.string_to_quoted!("if == :enabled"))
  end

  test "quoted conditional branch keys stay contextual" do
    for source <- [
          ~s|if(true, "do": 1, 'else': 2)|,
          ~s|if false, "do": 1, 'else': 2|
        ] do
      assert evaluate(emit(source)) ==
               evaluate(Code.string_to_quoted!(source, emit_warnings: false))
    end

    assert evaluate(emit(~s|%{"do": 1, "else": 2}|)) == %{do: 1, else: 2}
  end

  test "conditionals accept explicit native keyword lists and branch groups" do
    for source <- [
          "if true, [do: 1, else: 2]",
          "if(true, [1, 2], [3, 4])",
          "if true, [do: [1, 2], else: [3, 4]]",
          ~s|if(false, ["do": 1, 'else': 2])|,
          "cond([do: (true -> 1)])",
          "cond(do: (false -> 1; true -> 2))",
          ~s|cond(["do": (false -> 1; true -> 2)])|,
          "cond [do: (false -> 1; true -> 2)]",
          "cond do: (false -> 1; true -> 2)",
          "cond([do: (false -> 1; true -> 2),])"
        ] do
      assert evaluate(emit(source)) ==
               evaluate(Code.string_to_quoted!(source, emit_warnings: false)),
             source
    end
  end

  test "a parenthesized negation works as a membership operand" do
    source = "(not true) in [false]"
    assert evaluate(emit(source))
    assert evaluate(Code.string_to_quoted!(source))
  end

  test "native pins are optional for portable Ash template calls" do
    for source <- [
          "actor(:id)",
          "arg(:id)",
          "context(:id)",
          "ref(:id)",
          "atomic_ref(:points)",
          "combinations(:id)",
          "tenant()"
        ] do
      assert emit("^" <> source) == emit(source), source
    end

    assert_raise CompileError,
                 ~r/expected a static literal, Ash template call, named implementation/,
                 fn ->
                   emit("^my_host_variable")
                 end
  end

  test "actor and context templates accept the same static map keys as native Ash" do
    context = %{99 => 1, scores: %{42 => %{{:kind, "public"} => 9}}}
    actor = %{65 => %{66 => 2}}

    for source <- [
          ~s|^context([:scores, 42, {:kind, "public"}])|,
          "^context(99)",
          "^actor(~c|AB|)"
        ] do
      native = Code.string_to_quoted!(source)

      assert fill_template(emit(source), context, actor) ==
               fill_template(native, context, actor)
    end

    assert_raise CompileError, ~r/invalid key or path for template 'context'/, fn ->
      emit("^context([:scores, choose_key()])")
    end
  end

  test "template references may compose a relationship path from other template helpers" do
    for source <- [
          "^ref([arg(:owner)], :name)",
          "^ref([context(:owner), actor(:team)], :name)"
        ] do
      native = Code.string_to_quoted!(source)
      templates = %{args: %{owner: :author}, context: %{owner: :manager}, actor: %{team: :team}}

      assert fill_template(emit(source), templates.context, templates.actor, templates.args) ==
               fill_template(native, templates.context, templates.actor, templates.args)
    end

    assert_raise CompileError, ~r/invalid key or path for template 'ref'/, fn ->
      emit(~S|^ref([String.to_atom("author")], :name)|)
    end
  end

  test "static pins retain their Ash meaning for scalars and nested literals" do
    for source <- [
          "^1 + ^2",
          "-^2",
          "^(-2)",
          "not ^false",
          "2 in ^[1, 2]",
          "^%{points: [1, 2], status: :draft}",
          "^%{:key => {:limit, 10}}",
          "^({:limit, low: 1, high: 10})",
          "^({:limit, [low: 1], high: 10})",
          "^%URI{scheme: \"https\"}",
          "^URI",
          "^~D[2026-12-01]",
          ~s|^Decimal.new("0.0816")|,
          "^Decimal.new(-1, 816, -4)",
          "^Decimal.new(-12)",
          "^Decimal.from_float(-0.0816)",
          "^Decimal.new(Decimal.from_float(1.25))",
          "^Date.new!(2026, 12, 4, Calendar.ISO)",
          ~s|^Date.from_iso8601!("2026-12-04")|,
          "^Time.new!(8, 30, 0, {123_000, 3}, Calendar.ISO)",
          ~s|^Time.from_iso8601!("08:30:00.123", Calendar.ISO)|,
          "^NaiveDateTime.new!(2026, 12, 4, 8, 30, 0, {123_000, 3})",
          "^NaiveDateTime.new!(Date.new!(2026, 12, 4), Time.new!(8, 30, 0))",
          ~s|^NaiveDateTime.from_iso8601!("2026-12-04T08:30:00", Calendar.ISO)|,
          "^DateTime.from_unix!(5_000, :millisecond, Calendar.ISO)",
          ~s|^DateTime.from_naive!(~N[2026-12-04 08:30:00], "Etc/UTC", Calendar.UTCOnlyTimeZoneDatabase)|,
          ~s|^DateTime.new!(~D[2026-07-04], ~T[08:30:00], "Europe/London", Tz.TimeZoneDatabase)|,
          ~s|^Ash.CiString.new("Draft")|,
          ~s|^Ash.CiString.new("Draft", :lower)|,
          ~s|^Ash.CiString.new("Draft", nil)|,
          ~s|^Ash.CiString.new(Ash.CiString.new("Draft"), :upper)|,
          "^Ash.CiString.new(nil)",
          "^Ash.Range.empty()",
          "^Decimal.new(1, :inf, 0)",
          "^Decimal.new(1, :NaN, 0)",
          "^Duration.new!(minute: 5)",
          "^:timer.seconds(1.25)",
          "^:timer.minutes(2)",
          "^:timer.hours(3)",
          "^:timer.hms(1, 2, 3)",
          "^Duration.new!([])",
          "^Duration.new!([day: 1, microsecond: {1000, 6}])",
          "^Duration.new!(%{:week => 1, :minute => -1})",
          "^<<?A, ?B>>",
          "(^%{foo: :bar})[:foo]",
          ~s|^%{"external-id" => "string", "external-id": 42}|,
          ~s|%{"review-state": true}[:"review-state"]|,
          ~s|%{"review-state" => false}["review-state"]|
        ] do
      assert evaluate(emit(source)) == evaluate(Code.string_to_quoted!(source)), source
    end

    assert evaluate(emit(~s|^decimal("10.25")|)) == Decimal.new("10.25")
    assert evaluate(emit(~s|^{"external-id": 42}|)) == {["external-id": 42]}
    assert evaluate(emit(~s|^Duration.new!(["day": 1])|)) == Duration.new!(day: 1)
    assert evaluate(emit(~S/^~i|Draft|u/)) == Ash.CiString.new("Draft", :upper)
    regex = evaluate(emit("^~r/^foo/i"))
    assert Regex.source(regex) == "^foo"
    assert Regex.match?(regex, "FOO")
    refute Regex.match?(regex, "seafood")

    regex = evaluate(emit(~S|^Regex.compile!("^draft$", [:caseless])|))
    assert Regex.match?(regex, "DRAFT")
    refute Regex.match?(regex, "republished draft")

    regex = evaluate(emit(~S|^~R/^#{tag}$/|))
    assert Regex.match?(regex, ~S|#{tag}|)
    refute Regex.match?(regex, "tag")
  end

  test "native temporal constructors diagnose invalid static inputs" do
    for {source, message} <- [
          {"Date.new!(2025, 2, 29)", "invalid Date.new! literal"},
          {"Time.new!(8, 30)", "expected 3 or 4 or 5 arguments"},
          {"Date.new!(current_year(), 12, 4)", "expected static temporal arguments"},
          {"Date.new!(2026, 12, 4, Example.Calendar)", "expected static temporal arguments"},
          {~s|Date.new!(2026, 12, 4, :"Elixir.Example.Calendar")|,
           "expected static temporal arguments"}
        ] do
      assert Exception.message(assert_raise(CompileError, fn -> emit(source) end)) =~ message
    end
  end

  if Code.ensure_loaded?(Decimal) and function_exported?(Decimal, :parse, 2) do
    test "native decimal keyword limits use Decimal's parsing behavior" do
      for source <- [
            ~s|^Decimal.new("1.300", max_digits: 4)|,
            ~s|^Decimal.new("1.300", ["max_digits": 4, max_exponent: :infinity])|
          ] do
        assert evaluate(emit(source)) ==
                 evaluate(Code.string_to_quoted!(source, emit_warnings: false))
      end

      assert_raise CompileError, ~r/within the specified limits/, fn ->
        emit(~s|^Decimal.new("1.300", max_digits: 2)|)
      end
    end
  end

  test "native Ash value constructors report invalid static arguments" do
    for {source, message} <- [
          {~s|Ash.CiString.new("draft", :mixed)|, "expected :lower, :upper, or nil casing"},
          {"Ash.CiString.new(choose_label())", "expected a static string"},
          {"Ash.Range.empty(:integer)", "expected no arguments"},
          {"Decimal.from_float(1)", "expected one static float"},
          {"Decimal.from_float(read_value())", "expected one static float"},
          {~s|Decimal.new("1.5", max_digts: 4)|, "expected max_digits or max_exponent"}
        ] do
      assert Exception.message(assert_raise(CompileError, fn -> emit(source) end)) =~ message
    end
  end

  test "tuple keyword options must follow every positional element" do
    assert_raise CompileError, ~r/keyword options must be last in a tuple/, fn ->
      emit("{:limit, low: 1, 10}")
    end
  end

  test "pins reject expressions that would require evaluating host code" do
    for source <- [
          "^System.get_env(\"SPARK_EXAMPLE\")",
          "^Date.utc_today()",
          "^Duration.new!(minute: value())",
          "^:timer.seconds(fetch())",
          "^Decimal.new(fetch())",
          "^(1 + 2)",
          "^map[:key]",
          "^[1, field]",
          "^%{field => value}",
          "^%URI{scheme: fetch()}",
          "^%{allowed: implementation(bound), blocked: choose()}"
        ] do
      assert_raise CompileError,
                   ~r/expected a static literal, Ash template call, named implementation/,
                   fn ->
                     emit(source)
                   end
    end
  end

  defp emit(source) do
    [node] = Parser.parse!("operators.spark", "filter expr(#{source})")
    [{:call, "expr", [expression]}] = node.arguments
    Expression.emit(expression, node, %{})
  end

  defp assert_rendered_parity(source) do
    native = Code.string_to_quoted!(source, emit_warnings: false)

    generated =
      source
      |> emit()
      |> Macro.to_string()
      |> Code.string_to_quoted!(emit_warnings: false)

    assert semantic_tree(generated) == semantic_tree(native), source
  end

  defp semantic_tree(ast) do
    ast
    |> Macro.postwalk(fn
      {:__block__, _, [expression]} -> expression
      node -> node
    end)
    |> without_metadata()
  end

  defp without_metadata(ast) do
    Macro.prewalk(ast, fn
      {name, metadata, args} when is_list(metadata) -> {name, [], args}
      node -> node
    end)
  end

  defp fill_template(ast, context, actor, args \\ %{}) do
    {template, _} =
      Code.eval_quoted(
        quote do
          import Ash.Expr
          expr(unquote(ast))
        end
      )

    Ash.Expr.fill_template(template, context: context, actor: actor, args: args)
  end

  defp evaluate(ast) do
    {expression, _} =
      Code.eval_quoted(
        quote do
          require Ash.Expr
          Ash.Expr.expr(unquote(ast))
        end
      )

    Ash.Expr.eval!(expression)
  end
end
