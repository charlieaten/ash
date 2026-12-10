# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.DiagnosticsTest do
  use ExUnit.Case, async: false

  alias Ash.SparkFile.Diagnostics

  defmodule CompiledFieldPolicies do
    use Spark.Dsl.Fragment, of: Ash.Resource, authorizers: [Ash.Policy.Authorizer]

    field_policies do
      field_policy :secret do
        authorize_if always()
      end
    end
  end

  defmodule HostRange do
    use Ash.Type.NewType, subtype_of: :range

    @impl true
    def type_constraints(constraints, inherited) do
      super(constraints, inherited) |> Keyword.put(:inner_type, :integer)
    end
  end

  defmodule HostFixedInvalidRange do
    use Ash.Type.NewType,
      subtype_of: :range,
      constraints: [inner_type: :integer, lower: [inclusive?: false]]
  end

  defmodule HostConstrainedInteger do
    use Ash.Type.NewType, subtype_of: :integer

    @impl true
    def constraints, do: super() ++ [threshold: [type: :integer]]
  end

  defmodule HasText do
    use Ash.CustomExpression, name: :has_text, arguments: [[:string]]

    def expression(_data_layer, _arguments), do: :unknown
  end

  defmodule CheckExpression do
    use Ash.Resource.Validation

    @impl true
    def validate(_subject, _options, _context), do: :ok
  end

  defmodule RunExpression do
    use Ash.Resource.Actions.Implementation

    @impl true
    def run(input, options, _context) do
      Ash.Expr.eval(options[:expression], resource: input.resource)
    end
  end

  defmodule RejectingSignalDelivery do
    @behaviour Ash.Signals.Delivery

    @impl true
    def deliver(_signals, _listeners, _opts, _context), do: :ok

    @impl true
    def verify_listener(_listener, _signal, _opts, _dsl_state),
      do: {:error, "Unsupported delivery configuration"}
  end

  defmodule PrivateDataLayerPredicate do
    use Ash.Query.Function, name: :private_match, predicate?: true

    def args, do: [[:string, :string]]
    def private?, do: true
  end

  defmodule PlainDataLayerFunction do
    use Ash.Query.Function, name: :layer_value
    def args, do: [[], [:string, {:keyword, fields: [width: [type: :integer]]}]]
  end

  defmodule FunctionDataLayer do
    use Spark.Dsl.Extension
    @behaviour Ash.DataLayer

    defdelegate resource_to_query(resource, domain), to: Ash.DataLayer.Simple
    defdelegate can?(resource, feature), to: Ash.DataLayer.Simple

    def functions(resource) do
      Ash.Test.Manifest.FakeDataLayer.functions(resource) ++
        [PrivateDataLayerPredicate, PlainDataLayerFunction]
    end
  end

  defmodule MissingProviderDependency do
    use Spark.Dsl.Extension,
      sections: [],
      add_extensions: [Ash.SparkFile.UninstalledUseOptionDependency]
  end

  defmodule CatalogExtension do
    @queries %Spark.Dsl.Section{name: :queries, schema: [limit: [type: :non_neg_integer]]}
    @catalog %Spark.Dsl.Section{name: :catalog, sections: [@queries]}
    use Spark.Dsl.Extension, sections: [@catalog]
  end

  defmodule CatalogPatch do
    @attribute Ash.Resource.Dsl.sections()
               |> Enum.find(&(&1.name == :attributes))
               |> Map.fetch!(:entities)
               |> Enum.find(&(&1.name == :attribute))

    @patch %Spark.Dsl.Patch.AddEntity{
      section_path: [:attributes],
      entity: %{
        @attribute
        | name: :catalog_key,
          schema: Keyword.delete(@attribute.schema, :public?)
      }
    }

    @settings %Spark.Dsl.Section{name: :catalog_keys, schema: [enabled?: [type: :boolean]]}
    use Spark.Dsl.Extension, sections: [@settings], dsl_patches: [@patch]
  end

  defmodule AlternateCatalogPatch do
    [patch] = CatalogPatch.dsl_patches()

    @patch %{
      patch
      | entity: %{
          patch.entity
          | schema: Keyword.put(patch.entity.schema, :public?, type: :boolean)
        }
    }
    use Spark.Dsl.Extension, dsl_patches: [@patch]
  end

  test "unresolved sections, syntax errors, and unknown declarations accumulate across files" do
    article = """
    spark 1
    resource SparkDiagnostics.Article do
      storage embedded
      ranking implementation("unconfigured")
      attributes do
        attribute(:title, :string)
        foobar :summary
        uuid_primary_key(:id)
      end
      search do end
    end
    """

    review = """
    spark 1
    resource SparkDiagnostics.Review do
      attributes do
        attribute :rating, :integer, pubic?: true
      end
    end
    """

    diagnostics = Diagnostics.check([{"review.spark", review}, {"article.spark", article}])

    assert Enum.map(diagnostics, &{&1.file, &1.line, &1.column, &1.end_column, &1.message}) == [
             {"article.spark", 4, 2, 9, "unknown resource section 'ranking'"},
             {"article.spark", 6, 13, 14, "write attribute declarations without parentheses"},
             {"article.spark", 7, 4, 10,
              "Unknown declaration 'foobar' in the 'attributes' section"},
             {"article.spark", 8, 20, 21,
              "write uuid_primary_key declarations without parentheses"},
             {"article.spark", 10, 2, 8, "unknown resource section 'search'"},
             {"review.spark", 2, 0, 8,
              "resource must declare its domain with 'domain ModuleName'"},
             {"review.spark", 4, 33, 39, "Unknown option 'pubic?' on the 'attribute' declaration"}
           ]
  end

  test "an incomplete file does not suppress DSL diagnostics in another file" do
    unfinished = "spark 1\nresource SparkDiagnostics.Unfinished do"

    complete = """
    spark 1
    resource SparkDiagnostics.Ready do
      storage embedded
      attributes do
        attribute :title, :string, pubic?: true
      end
    end
    """

    assert [
             %{
               file: "ready.spark",
               line: 5,
               column: 31,
               end_column: 37,
               message: "Unknown option 'pubic?' on the 'attribute' declaration"
             },
             %{
               file: "unfinished.spark",
               line: 2,
               column: 37,
               end_column: 39,
               message: "unclosed block; expected 'end'"
             }
           ] = Diagnostics.check([{"unfinished.spark", unfinished}, {"ready.spark", complete}])
  end

  test "a parser error preserves native diagnostics from independent files" do
    broken = """
    spark 1
    alias SparkDiagnostics.Independent.Incomplete, as: Incomplete
    resource Incomplete do
    """

    dependent = """
    spark 1
    resource SparkDiagnostics.Independent.Dependent do
      storage embedded
      relationships do
        belongs_to :incomplete, SparkDiagnostics.Independent.Incomplete
      end
      calculations do
        calculate :broken, :string, expr(missing_dependent)
      end
    end
    """

    ready = """
    spark 1
    resource SparkDiagnostics.Independent.Ready do
      storage embedded
      attributes do attribute :title, :string end
      actions do
        read :list do
          primary? true
          argument :match, :string
          filter expr(title == ^arg(:match))
        end
      end
      calculations do
        calculate :broken, :string, expr(missing_ready)
      end
    end
    """

    on_exit(fn ->
      :code.purge(SparkDiagnostics.Independent.Ready)
      :code.delete(SparkDiagnostics.Independent.Ready)
    end)

    {diagnostics, catalog} =
      Diagnostics.check_with_expression_catalog(
        [{"broken.spark", broken}, {"dependent.spark", dependent}, {"ready.spark", ready}],
        []
      )

    assert [%{severity: :error, message: "unclosed block; expected 'end'"}] =
             Enum.filter(diagnostics, &(&1.file == "broken.spark"))

    refute Enum.any?(diagnostics, &(&1.file == "dependent.spark"))
    refute :code.is_loaded(SparkDiagnostics.Independent.Dependent)

    assert Enum.any?(diagnostics, fn diagnostic ->
             diagnostic.file == "ready.spark" && diagnostic.line == 6 &&
               diagnostic.severity == :warning &&
               String.starts_with?(diagnostic.message, "Primary read action")
           end)

    assert Enum.any?(diagnostics, fn diagnostic ->
             diagnostic.file == "ready.spark" && diagnostic.line == 13 &&
               diagnostic.severity == :error && diagnostic.message =~ "missing_ready"
           end)

    assert Map.has_key?(catalog, "SparkDiagnostics.Independent.Ready")
  end

  test "partial diagnostics keep healthy resources in a shared inferred domain" do
    ready = """
    spark 1
    resource SparkDiagnostics.SharedDomain.Ready do
      domain SparkDiagnostics.SharedDomain
      storage ets
      attributes do uuid_primary_key :id end
      actions do
        read :list do
          primary? true
          argument :match, :string
        end
      end
    end
    """

    dependent = """
    spark 1
    resource SparkDiagnostics.SharedDomain.Dependent do
      domain SparkDiagnostics.SharedDomain
      storage ets
      attributes do uuid_primary_key :id end
      relationships do belongs_to :broken, SparkDiagnostics.SharedDomain.Broken end
    end
    """

    broken = """
    spark 1
    resource SparkDiagnostics.SharedDomain.Broken do
      domain SparkDiagnostics.SharedDomain
      storage ets
      attributes do invalid :title, :string end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.SharedDomain,
            SparkDiagnostics.SharedDomain.Ready,
            SparkDiagnostics.SharedDomain.Dependent,
            SparkDiagnostics.SharedDomain.Broken
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    {diagnostics, catalog} =
      Diagnostics.check_with_expression_catalog(
        [{"ready.spark", ready}, {"dependent.spark", dependent}, {"broken.spark", broken}],
        []
      )

    assert [
             %{
               file: "broken.spark",
               severity: :error,
               message: "Unknown declaration 'invalid' in the 'attributes' section"
             },
             %{file: "ready.spark", line: 7, severity: :warning, message: message}
           ] = diagnostics

    assert message =~ "Primary read action"

    assert Ash.Domain.Info.resources(SparkDiagnostics.SharedDomain) == [
             SparkDiagnostics.SharedDomain.Ready
           ]

    assert Map.keys(catalog) == ["SparkDiagnostics.SharedDomain.Ready"]
    refute :code.is_loaded(SparkDiagnostics.SharedDomain.Broken)
    refute :code.is_loaded(SparkDiagnostics.SharedDomain.Dependent)
  end

  test "nested native errors leave independent pagination actions and corrected buffers intact" do
    source = """
    spark 1
    resource SparkDiagnostics.PaginationRecovery.BadBlock do
      storage embedded
      actions do
        read :list do
          pagination do
            offset? true
            default_limit 0
          end
        end
      end
    end

    resource SparkDiagnostics.PaginationRecovery.BadInline do
      storage embedded
      actions do
        read :list do
          pagination keyset?: true, required?: :maybe
        end
      end
    end

    resource SparkDiagnostics.PaginationRecovery.Ready do
      storage embedded
      actions do
        read :list do
          pagination offset?: true, default_limit: 3
        end
      end
    end
    """

    prefix = "SparkDiagnostics.PaginationRecovery."
    file = "pagination_recovery.spark"
    modules = Enum.map(~w(BadBlock BadInline Ready), &(prefix <> &1))

    on_exit(fn ->
      for name <- modules do
        module = Module.concat([name])
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert {[limit, required] = errors, catalog} =
             Diagnostics.check_with_expression_catalog([{file, source}], [])

    assert Map.keys(catalog) == [prefix <> "Ready"]
    lines = String.split(source, "\n")

    assert Enum.map(errors, fn issue ->
             assert issue.severity == :error
             assert issue.file == file
             line = Enum.at(lines, issue.line - 1)
             binary_part(line, issue.column, issue.end_column - issue.column)
           end) == ["0", ":maybe"]

    assert limit.message =~ "expected positive integer"
    assert required.message =~ "expected boolean"

    fixed =
      source
      |> String.replace("default_limit 0", "default_limit 2")
      |> String.replace(":maybe", "true")

    assert {[], catalog} = Diagnostics.check_with_expression_catalog([{file, fixed}], [])
    assert Enum.sort(Map.keys(catalog)) == modules
  end

  test "native compile errors preserve feedback for independent modules in the same file" do
    source = """
    spark 1
    resource SparkDiagnostics.NativeRecovery.Broken do
      domain SparkDiagnostics.NativeRecovery
      storage ets
      attributes do uuid_primary_key :id end
      actions do
        read :first, primary?: true
        read :second, primary?: true
      end
    end

    resource SparkDiagnostics.NativeRecovery.Ready do
      domain SparkDiagnostics.NativeRecovery
      storage ets
      attributes do uuid_primary_key :id end
      actions do
        read :list do
          primary? true
          argument :match, :string
        end
      end
    end

    resource SparkDiagnostics.NativeRecovery.Dependent do
      domain SparkDiagnostics.NativeRecovery
      storage ets
      attributes do uuid_primary_key :id end
      relationships do belongs_to :broken, SparkDiagnostics.NativeRecovery.Broken end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.NativeRecovery,
            SparkDiagnostics.NativeRecovery.Broken,
            SparkDiagnostics.NativeRecovery.Ready,
            SparkDiagnostics.NativeRecovery.Dependent
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    {diagnostics, catalog} =
      Diagnostics.check_with_expression_catalog([{"native_recovery.spark", source}], [])

    assert [
             %{file: "native_recovery.spark", line: 8, severity: :error, message: error},
             %{file: "native_recovery.spark", line: 17, severity: :warning, message: warning}
           ] = diagnostics

    assert error =~ "Multiple actions of type read"
    assert warning =~ "Primary read action"
    assert Map.keys(catalog) == ["SparkDiagnostics.NativeRecovery.Ready"]

    assert Ash.Domain.Info.resources(SparkDiagnostics.NativeRecovery) == [
             SparkDiagnostics.NativeRecovery.Ready
           ]

    refute :code.is_loaded(SparkDiagnostics.NativeRecovery.Broken)
    refute :code.is_loaded(SparkDiagnostics.NativeRecovery.Dependent)
  end

  test "syntax errors preserve independent checks before and after the broken resource" do
    source = """
    spark 1
    resource SparkDiagnostics.Recovery.Before do
      storage embedded
      attributes do invalid_before :title, :string end
    end

    resource SparkDiagnostics.Recovery.Broken do
      storage embedded
      actions do
        create :publish do
          validate present :title
        end
      end
    end

    alias Ash.Resource.Validation.Builtins, as: Checks

    resource SparkDiagnostics.Recovery.After do
      storage embedded
      attributes do invalid_after :title, :string end
      actions do
        create :publish do
          validate Checks.present(:title)
        end
      end
    end
    """

    assert [
             %{
               line: 4,
               message: "Unknown declaration 'invalid_before' in the 'attributes' section"
             },
             %{line: 11, message: "write the 'present' helper call with parentheses"},
             %{
               line: 20,
               message: "Unknown declaration 'invalid_after' in the 'attributes' section"
             }
           ] = Diagnostics.check([{"recovery.spark", source}])

    assert_raise CompileError, ~r/helper call with parentheses/, fn ->
      Ash.SparkFile.compile!([{"recovery.spark", source}])
    end
  end

  test "the next file-level declaration is checked after a missing resource end" do
    source = """
    spark 1
    resource SparkDiagnostics.UnclosedResource do
      storage embedded

    resource SparkDiagnostics.NextResource do
      storage embedded
      attributes do invalid_field :title, :string end
    end
    """

    assert [
             %{line: 2, message: "unclosed block; expected 'end'"},
             %{
               line: 7,
               message: "Unknown declaration 'invalid_field' in the 'attributes' section"
             }
           ] = Diagnostics.check([{"missing_end.spark", source}])
  end

  test "recoverable module and resource header errors preserve sibling diagnostics" do
    source = """
    spark 1
    resource SparkDiagnostics.Legacy {
      storage embedded
    }
    resource SparkDiagnostics.NoBlock
    resource SparkDiagnostics.Header do
      storage broken
      storage embedded
      use_options do
        primary_read_warnin? false
        unrecognized? true
      end
      attributes do
        attribute :title, :string, pubic?: true
      end
    end
    resource SparkDiagnostics.Header do storage embedded end
    """

    other = """
    spark 1
    resource SparkDiagnostics.OtherHeader do
      storage embedded
      attributes do
        attribute :amount, :integer, pubic?: true
      end
    end
    """

    expected = [
      {2, "{", "write resource blocks with 'do' and 'end'"},
      {5, "resource",
       "expected a resource, domain, enum, new_type, typed_struct, signals, reactor, or fragment block"},
      {7, "broken", ~s|unknown storage "broken"|},
      {8, "storage", ~s|duplicate resource section "storage"|},
      {10, "primary_read_warnin?", "unknown Ash use option :primary_read_warnin?"},
      {11, "unrecognized?", "unknown Ash use option :unrecognized?"},
      {14, "pubic?", "Unknown option 'pubic?' on the 'attribute' declaration"},
      {17, "resource", "duplicate module SparkDiagnostics.Header"}
    ]

    {header_diagnostics, other_diagnostics} =
      Diagnostics.check([{"headers.spark", source}, {"other.spark", other}])
      |> Enum.split_with(&(&1.file == "headers.spark"))

    assert length(header_diagnostics) == length(expected)

    for {diagnostic, {line, token, message}} <- Enum.zip(header_diagnostics, expected) do
      {column, length} = source |> String.split("\n") |> Enum.at(line - 1) |> :binary.match(token)

      assert diagnostic == %{
               file: "headers.spark",
               line: line,
               column: column,
               end_column: column + length,
               severity: :error,
               message: message
             }
    end

    assert [%{line: 5, message: "Unknown option 'pubic?' on the 'attribute' declaration"}] =
             other_diagnostics
  end

  test "independent setter, schema, and lowering errors survive in one resource" do
    source = """
    spark 1
    resource SparkDiagnostics.IndependentErrors do
      storage embedded
      attributes do
        attribute :title, :string do
          allow_nil?(false)
          public?(true)
          descripton "Title"
          default implementation(missing_title)
        end
        attribute :amount, :decimal, default: Decimal.from_float(1)
      end
    end
    """

    assert [
             %{
               line: 6,
               column: 16,
               end_column: 17,
               message: "write the 'allow_nil?' option without parentheses"
             },
             %{
               line: 7,
               column: 13,
               end_column: 14,
               message: "write the 'public?' option without parentheses"
             },
             %{
               line: 8,
               column: 6,
               end_column: 16,
               message: "Unknown declaration 'descripton' in the 'attribute' block"
             },
             %{
               line: 9,
               column: 29,
               end_column: 42,
               message: "no implementation bound for 'missing_title'"
             },
             %{
               line: 11,
               column: 42,
               end_column: 60,
               message:
                 "replace Decimal.from_float with decimal(...) with a string or a named host value"
             }
           ] = Diagnostics.check([{"independent.spark", source}])

    assert_raise CompileError, ~r/write the 'allow_nil\?' option without parentheses/, fn ->
      Ash.SparkFile.compile!([{"independent.spark", source}])
    end
  end

  test "inferred domains cannot replace declared modules" do
    name = "SparkDiagnostics.InferredConflict.Workflow"

    resources = """
    spark 1
    resource SparkDiagnostics.InferredConflict.Post do
      domain #{name}
      storage ets
      attributes do uuid_primary_key :id end
    end
    resource SparkDiagnostics.InferredConflict.Comment do
      domain #{name}
      storage ets
      attributes do uuid_primary_key :id end
    end
    """

    reactor = """
    spark 1
    reactor #{name} do
      collect :output do argument :value, value("Spark") end
      return output
    end
    """

    sources = [{"members.spark", resources}, {"workflow.spark", reactor}]

    diagnostics = Diagnostics.check(sources)

    assert Enum.map(diagnostics, &{&1.file, &1.line, &1.severity}) == [
             {"members.spark", 3, :error},
             {"members.spark", 8, :error}
           ]

    for diagnostic <- diagnostics do
      text = Enum.at(String.split(resources, "\n"), diagnostic.line - 1)

      assert binary_part(text, diagnostic.column, diagnostic.end_column - diagnostic.column) ==
               name

      assert diagnostic.message ==
               "Cannot infer domain #{name} because it is a declared reactor module."
    end

    assert_raise CompileError, ~r/Cannot infer domain .* declared reactor module/, fn ->
      Ash.SparkFile.compile!(sources)
    end
  end

  test "declared modules cannot replace structs or indexes generated by signals" do
    signals = """
    spark 1
    signals SparkDiagnostics.SignalConflict.Events do
      use_options fragments: [SparkDiagnostics.SignalConflict.Fragment]
    end
    fragment SparkDiagnostics.SignalConflict.Fragment for signals do
      signals do
        signal :published do argument :title, :string end
      end
    end
    """

    structs = """
    spark 1
    typed_struct SparkDiagnostics.SignalConflict.Events.Published do
      typed_struct do field :conflict, :string end
    end
    typed_struct Ash.Signals.Index.SparkDiagnostics.SignalConflict.Events do
      typed_struct do field :conflict, :string end
    end
    """

    sources = [{"events.spark", signals}, {"structs.spark", structs}]
    diagnostics = Diagnostics.check(sources)

    assert Enum.map(diagnostics, &{&1.file, &1.line, &1.severity}) == [
             {"structs.spark", 2, :error},
             {"structs.spark", 5, :error}
           ]

    assert Enum.map(diagnostics, fn diagnostic ->
             text = Enum.at(String.split(structs, "\n"), diagnostic.line - 1)
             binary_part(text, diagnostic.column, diagnostic.end_column - diagnostic.column)
           end) == [
             "SparkDiagnostics.SignalConflict.Events.Published",
             "Ash.Signals.Index.SparkDiagnostics.SignalConflict.Events"
           ]

    assert [signal, index] = diagnostics

    assert signal.message =~
             "generated as a signal struct from SparkDiagnostics.SignalConflict.Events"

    assert index.message =~
             "generated as a signal index for SparkDiagnostics.SignalConflict.Events"

    assert_raise CompileError, ~r/already generated as a signal struct/, fn ->
      Ash.SparkFile.compile!(sources)
    end
  end

  test "signals cannot generate the same struct from distinct names" do
    events = """
    spark 1
    signals SparkDiagnostics.SignalNames.Events do
      use_options fragments: [SparkDiagnostics.SignalNames.Fragment]
      signals do
        signal :post_published do argument :title, :string end
      end
    end
    """

    fragment = """
    spark 1
    fragment SparkDiagnostics.SignalNames.Fragment for signals do
      signals do
        signal :post__published do argument :date, :date end
      end
    end
    """

    sources = [{"events.spark", events}, {"fragment.spark", fragment}]

    assert [event, inherited] = Diagnostics.check(sources)

    for {diagnostic, {file, source}, name} <- [
          {event, hd(sources), ":post_published"},
          {inherited, List.last(sources), ":post__published"}
        ] do
      assert diagnostic.file == file
      assert diagnostic.severity == :error

      assert diagnostic.message =~
               "SparkDiagnostics.SignalNames.Events.PostPublished is generated more than once"

      text = Enum.at(String.split(source, "\n"), diagnostic.line - 1)

      assert binary_part(text, diagnostic.column, diagnostic.end_column - diagnostic.column) ==
               name
    end

    assert_raise CompileError, ~r/PostPublished is generated more than once/, fn ->
      Ash.SparkFile.compile!(sources)
    end
  end

  test "repeating a signal name under the host and a fragment marks both names" do
    events = """
    spark 1
    signals SparkDiagnostics.DuplicateSignal.Events do
      use_options fragments: [SparkDiagnostics.DuplicateSignal.Fragment]
      signals do
        signal :published do argument :title, :string end
      end
    end
    """

    fragment = """
    spark 1
    fragment SparkDiagnostics.DuplicateSignal.Fragment for signals do
      signals do
        signal :published do argument :version, :integer end
      end
    end
    """

    sources = [{"events.spark", events}, {"fragment.spark", fragment}]
    diagnostics = Diagnostics.check(sources)

    assert Enum.map(diagnostics, &{&1.file, &1.line, &1.severity}) == [
             {"events.spark", 5, :error},
             {"fragment.spark", 4, :error}
           ]

    for {diagnostic, {_file, source}} <- Enum.zip(diagnostics, sources) do
      assert diagnostic.message =~ "Events.Published is generated more than once"
      line = Enum.at(String.split(source, "\n"), diagnostic.line - 1)

      assert binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column) ==
               ":published"
    end

    assert_raise CompileError, ~r/Events.Published is generated more than once/, fn ->
      Ash.SparkFile.compile!(sources)
    end
  end

  test "invalid signal argument names are underlined in their fragment" do
    host = """
    spark 1
    signals SparkDiagnostics.SignalFieldNames.Events do
      use_options fragments: [SparkDiagnostics.SignalFieldNames.Fields]
    end
    """

    fragment = """
    spark 1
    fragment SparkDiagnostics.SignalFieldNames.Fields for signals do
      signals do
        signal :published do
          argument :title, :string
          argument :title, :integer
          argument :signal_id, :string
          argument :__struct__, :string
        end
        signal :confirmed do
          argument :title, :string
        end
      end
    end
    """

    diagnostics = Diagnostics.check([{"events.spark", host}, {"fields.spark", fragment}])

    assert Enum.map(diagnostics, fn diagnostic ->
             assert %{file: "fields.spark", severity: :error} = diagnostic
             line = Enum.at(String.split(fragment, "\n"), diagnostic.line - 1)

             name =
               binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)

             {name, diagnostic.message}
           end) == [
             {":title", ~s(Signal argument "title" is declared more than once.)},
             {":title", ~s(Signal argument "title" is declared more than once.)},
             {":signal_id",
              "`signal_id` is reserved: every signal has a `signal_id`, generated when it is emitted."},
             {":__struct__", "`__struct__` is reserved for the generated payload struct."}
           ]
  end

  test "resource Inspect collisions use Ash's native schema decision after fragments" do
    resource = """
    spark 1
    resource SparkDiagnostics.InspectConflict.Post do
      domain SparkDiagnostics.InspectConflict
      storage ets
      use_options fragments: [SparkDiagnostics.InspectConflict.Fields]
    end
    fragment SparkDiagnostics.InspectConflict.Fields for resource do
      attributes do uuid_primary_key :id end
    end
    """

    owner = "Inspect.SparkDiagnostics.InspectConflict.Post"

    declaration = """
    spark 1
    typed_struct #{owner} do
      typed_struct do field :conflict, :string end
    end
    """

    sources = [{"resource.spark", resource}, {"inspect.spark", declaration}]

    assert [
             %{
               file: "inspect.spark",
               line: 2,
               column: first,
               end_column: last,
               severity: :error,
               message: message
             }
           ] =
             Diagnostics.check(sources)

    text = Enum.at(String.split(declaration, "\n"), 1)
    assert binary_part(text, first, last - first) == owner

    assert message ==
             "#{owner} conflicts with the Inspect implementation generated for SparkDiagnostics.InspectConflict.Post."

    generated =
      sources
      |> Enum.map(fn {file, source} ->
        {file, String.replace(source, "InspectConflict", "InspectBuildConflict")}
      end)
      |> Ash.SparkFile.compile!()

    assert_raise Ash.SparkFile.Parser.Error, ~r/conflicts with the Inspect implementation/, fn ->
      Code.compile_string(generated, "generated_inspect_conflict.ex")
    end

    resource =
      String.replace(
        resource,
        "  attributes do uuid_primary_key :id end",
        "  actions do action :ping end"
      )

    assert [] = Diagnostics.check([{"resource.spark", resource}, {"inspect.spark", declaration}])
  end

  test "code interface namespaces cannot be overwritten by later Spark declarations" do
    resource = """
    spark 1
    resource SparkDiagnostics.InterfaceConflict.Post do
      domain SparkDiagnostics.InterfaceConflict.PostDomain
      storage ets
      attributes do uuid_primary_key :id end
      actions do defaults [:read] end
      code_interface do
        define :read_posts, action: :read, namespace: Queries
      end
    end
    resource SparkDiagnostics.InterfaceConflict.Comment do
      domain SparkDiagnostics.InterfaceConflict
      storage ets
      attributes do uuid_primary_key :id end
      actions do defaults [:read] end
    end
    domain SparkDiagnostics.InterfaceConflict do
      use_options fragments: [SparkDiagnostics.InterfaceConflict.Interface]
    end
    fragment SparkDiagnostics.InterfaceConflict.Interface for domain do
      resources do
        resource SparkDiagnostics.InterfaceConflict.Comment do
          namespace Queries
          define :read_posts, action: :read
        end
      end
    end
    """

    modules = """
    spark 1
    reactor SparkDiagnostics.InterfaceConflict.Post.Queries do
      collect :output do argument :value, value("Spark") end
      return output
    end
    reactor SparkDiagnostics.InterfaceConflict.Queries do
      collect :output do argument :value, value("Spark") end
      return output
    end
    """

    sources = [{"resource.spark", resource}, {"workflows.spark", modules}]
    diagnostics = Diagnostics.check(sources)

    assert Enum.map(diagnostics, &{&1.file, &1.line, &1.severity}) == [
             {"workflows.spark", 2, :error},
             {"workflows.spark", 6, :error}
           ]

    for {diagnostic, owner} <-
          Enum.zip(diagnostics, [
            "SparkDiagnostics.InterfaceConflict.Post",
            "SparkDiagnostics.InterfaceConflict"
          ]) do
      text = Enum.at(String.split(modules, "\n"), diagnostic.line - 1)

      assert binary_part(text, diagnostic.column, diagnostic.end_column - diagnostic.column) ==
               "#{owner}.Queries"

      assert diagnostic.message ==
               "#{owner}.Queries conflicts with a code interface namespace generated by #{owner}."
    end

    no_interfaces =
      resource
      |> String.replace("  code_interface do\n", "  code_interface do\n    define? false\n")
      |> String.replace("      namespace Queries\n", "")

    assert [] =
             Diagnostics.check([{"resource.spark", no_interfaces}, {"workflows.spark", modules}])

    generated =
      sources
      |> Enum.map(fn {file, source} ->
        {file, String.replace(source, "InterfaceConflict", "InterfaceBuildConflict")}
      end)
      |> Ash.SparkFile.compile!()

    assert_raise Ash.SparkFile.Parser.Error, ~r/conflicts with a code interface namespace/, fn ->
      Code.compile_string(generated, "generated_interface_conflict.ex")
    end
  end

  test "a section without a block does not break inferred domain registrations" do
    source = """
    spark 1
    resource SparkDiagnostics.BareDomain.Entry do
      domain SparkDiagnostics.BareDomain
      storage ets
      attributes do uuid_primary_key :id end
    end
    domain SparkDiagnostics.BareDomain do
      use_options validate_config_inclusion?: false
      resources
      execution do timout 100 end
    end
    """

    assert [
             %{
               line: 9,
               column: 2,
               end_column: 11,
               message: "write the 'resources' section as a 'do' and 'end' block"
             },
             %{
               line: 10,
               column: 15,
               end_column: 21,
               message: "Unknown declaration 'timout' in the 'execution' section"
             }
           ] = Diagnostics.check([{"resources.spark", source}])

    edited =
      source
      |> String.replace("  resources\n", "  resources do end\n")
      |> String.replace("timout ", "timeout ")

    assert [] = Diagnostics.check([{"resources.spark", edited}])

    assert Ash.SparkFile.compile!([{"resources.spark", edited}]) =~
             "resource(SparkDiagnostics.BareDomain.Entry)"
  end

  test "ambiguous patch diagnostics retain the providers alongside independent errors" do
    source = """
    spark 1
    resource SparkDiagnostics.Patched do
      storage embedded
      attributes do
        catalog_key :id, :uuid
        unrecognized :title
      end
    end
    """

    assert [
             %{line: 5, column: 4, end_column: 15, message: ambiguity},
             %{
               line: 6,
               message: "Unknown declaration 'unrecognized' in the 'attributes' section"
             }
           ] =
             Diagnostics.check([{"patched.spark", source}],
               extensions: [resource: [CatalogPatch, AlternateCatalogPatch]]
             )

    assert ambiguity =~ "ambiguous resource declaration 'catalog_key'"
    assert ambiguity =~ inspect(CatalogPatch)
    assert ambiguity =~ inspect(AlternateCatalogPatch)
  end

  test "options on a patched declaration come from its selected provider" do
    prefix = """
    spark 1
    resource SparkDiagnostics.CatalogKey do
      storage embedded
      catalog_keys do enabled? true end
      attributes do
    """

    extensions = [resource: [CatalogPatch, AlternateCatalogPatch]]

    labels =
      (prefix <> "    catalog_key :source, :string, ")
      |> Ash.SparkFile.Completion.items(extensions)
      |> Enum.map(& &1.label)

    assert "description" in labels
    refute "public?" in labels
  end

  test "syntax errors retain the exact Spark location" do
    assert [
             %{
               file: "invalid.spark",
               line: 2,
               column: 25,
               end_column: 27,
               severity: :error,
               message: message
             }
           ] =
             Diagnostics.check([{"invalid.spark", "spark 1\nresource Example.Invalid do"}])

    assert message =~ "unclosed block"
  end

  test "an invalid inline use option highlights its key" do
    source = """
    spark 1
    resource Example.Options do
      use_options data_layer: embedded,
        unrecognized?: true
    end
    """

    assert [
             %{
               file: "use_options.spark",
               line: 4,
               column: 4,
               end_column: 17,
               severity: :error,
               message: "unknown Ash use option :unrecognized?"
             }
           ] = Diagnostics.check([{"use_options.spark", source}])
  end

  test "an invalid inline named type option highlights its key" do
    source = """
    spark 1
    new_type Example.Label subtype_of: :string, constaints: []
    """

    assert [
             %{
               line: 2,
               column: 44,
               end_column: 54,
               severity: :error,
               message: "unknown new_type option 'constaints'"
             }
           ] = Diagnostics.check([{"type.spark", source}])
  end

  test "setup directives and named types reject alternate option spellings at their source" do
    for {source, token, message} <- [
          {"resource Example.Options do storage embedded; use_options([data_layer: embedded]) end",
           "(", "write use_options declarations without parentheses"},
          {"resource Example.Options do storage embedded; use_options [data_layer: embedded] end",
           "[", "write use_options options as keywords or a 'do' and 'end' block"},
          {"resource Example.Options do storage embedded; use_options data_layer: embedded do end end",
           "do", "put use_options options inside the 'do' block"},
          {"resource Example.Options do storage embedded; use_options do data_layer(embedded) end end",
           "(", "write the 'data_layer' option without parentheses"},
          {"enum(Example.Status, [values: [:open]])", "(",
           "write enum declarations without parentheses"},
          {"new_type Example.Label subtype_of: :string do end", "do",
           "put new_type options inside the 'do' block"},
          {"new_type Example.Label do subtype_of(:string) end", "(",
           "write the 'subtype_of' option without parentheses"}
        ] do
      assert [%{severity: :error, line: 2, message: ^message, column: first, end_column: last}] =
               Diagnostics.check([{"setup_syntax.spark", "spark 1\n" <> source <> "\n"}])

      assert binary_part(source, first, last - first) == token
    end
  end

  test "named type syntax errors preserve independent setup errors and native warnings" do
    source = """
    spark 1
    enum(SparkDiagnostics.Setup.Status, [values: [:draft]])
    resource SparkDiagnostics.Setup.Card do
      storage embedded
      use_options([primary_read_warning?: false])
    end
    """

    ready = """
    spark 1
    resource SparkDiagnostics.Setup.Ready do
      domain SparkDiagnostics.Setup
      storage ets
      attributes do uuid_primary_key :id end
      actions do
        read :list do
          primary? true
          argument :page, :integer
        end
      end
    end
    """

    diagnostics = Diagnostics.check([{"setup.spark", source}, {"ready.spark", ready}])

    assert [
             %{file: "ready.spark", severity: :warning, message: warning},
             %{file: "setup.spark", severity: :error, message: enum},
             %{file: "setup.spark", severity: :error, message: use_options}
           ] = diagnostics

    assert warning =~ "has arguments"
    assert enum == "write enum declarations without parentheses"
    assert use_options == "write use_options declarations without parentheses"
  end

  test "an unfinished option reports a syntax error at the option" do
    source = "spark 1\nnew_type Example.Title subtype_of: "

    assert [
             %{
               file: "unfinished.spark",
               line: 2,
               column: 23,
               end_column: 33,
               severity: :error,
               message: "expected a value"
             }
           ] =
             Diagnostics.check([{"unfinished.spark", source}])
  end

  test "parser errors highlight the invalid token after Unicode text" do
    line = ~s(    attribute :title, :string, description: "🍊", default: 12invalid)

    source =
      Enum.join(
        ["spark 1", "resource Example.Post do", "  attributes do", line, "  end", "end"],
        "\r\n"
      )

    assert [
             %{
               line: 4,
               column: 59,
               end_column: 68,
               severity: :error,
               message: ~s(unexpected token "12invalid")
             }
           ] = Diagnostics.check([{"unicode.spark", source}])

    assert_raise CompileError, ~r/unexpected token/, fn ->
      Ash.SparkFile.compile!([{"unicode.spark", source}])
    end
  end

  test "an invalid expression literal highlights its full source token" do
    source = """
    spark 1
    resource Example.Post do
      calculations do
        calculate :date, :date, expr(~D[2026-02-30])
      end
    end
    """

    assert [
             %{
               line: 4,
               column: 33,
               end_column: 47,
               severity: :error,
               message: "invalid date literal: :invalid_date"
             }
           ] = Diagnostics.check([{"dates.spark", source}])
  end

  test "an unfinished bare expression points to the closing token" do
    source = """
    spark 1
    resource SparkDiagnostics.BareExpression do
      storage embedded
      actions do
        read :filtered do
          filter expr do:
        end
      end
    end
    """

    assert [
             %{
               line: 7,
               column: 4,
               end_column: 7,
               severity: :error,
               message: "expected an expression"
             }
           ] =
             Diagnostics.check([{"bare_expression.spark", source}])
  end

  test "an invalid bracket path reports the affected calculation" do
    source = """
    spark 1
    resource SparkDiagnostics.AccessPath do
      storage embedded
      attributes do attribute :metadata, :map end
      calculations do
        calculate :bad, :term, expr(metadata[key])
      end
    end
    """

    assert [
             %{
               file: "bad_path.spark",
               line: 6,
               column: 4,
               end_column: 13,
               severity: :error,
               message: "key is not a valid path to get"
             }
           ] = Diagnostics.check([{"bad_path.spark", source}])
  end

  test "reports syntax and header errors from each source in the batch" do
    sources = [
      {"three.spark", "spark 1\nresource Example.Unclosed do"},
      {"two.spark", "spark 1\nresource Example.Valid do\n  domain none\nend"},
      {"one.spark", "spark 2\nresource Example.Version do\nend"}
    ]

    assert [
             %{file: "one.spark", line: 1, severity: :error, message: header},
             %{file: "three.spark", line: 2, severity: :error, message: unclosed}
           ] = Diagnostics.check(sources)

    assert header == "expected 'spark 1' at the start of the file"
    assert unclosed == "unclosed block; expected 'end'"

    assert_raise CompileError, ~r/unclosed block/, fn ->
      Ash.SparkFile.compile!(sources)
    end
  end

  test "points to an unknown declaration after another entry on the same line" do
    source = """
    spark 1
    resource SparkDiagnostics.SameLine do
      storage embedded
      attributes do
        attribute :title, :string; foobar :other
      end
    end
    """

    assert [%{line: 5, column: 31, end_column: 37, message: message}] =
             Diagnostics.check([{"same_line.spark", source}])

    assert message == "Unknown declaration 'foobar' in the 'attributes' section"
  end

  test "all unknown entries in a Spark section are reported together" do
    source = """
    spark 1
    resource SparkDiagnostics.UnknownEntries do
      storage embedded
      attributes do
        foobar :title, required: true
        attribute :label, :string
        foobar :content, required: true
      end
    end
    """

    assert [
             %{file: "unknown.spark", line: 5, severity: :error, message: message},
             %{file: "unknown.spark", line: 7, severity: :error, message: message}
           ] = Diagnostics.check([{"unknown.spark", source}])

    assert message == "Unknown declaration 'foobar' in the 'attributes' section"
  end

  test "unknown declarations in nested entity blocks are reported at their own lines" do
    source = """
    spark 1
    resource SparkDiagnostics.UnknownOptions do
      storage embedded
      attributes do
        attribute :title, :string do
          allow_nil false
          public? true
          max_length 10
        end
      end
      actions do
        read :by_title do
          argument :term, :string do
            allow_nill? false
          end
          filter expr(title == arg(:term))
        end
      end
    end
    """

    assert [
             %{file: "nested.spark", line: 6, severity: :error, message: first},
             %{file: "nested.spark", line: 8, severity: :error, message: second},
             %{file: "nested.spark", line: 14, severity: :error, message: third}
           ] = Diagnostics.check([{"nested.spark", source}])

    assert first == "Unknown declaration 'allow_nil' in the 'attribute' block"
    assert second == "Unknown declaration 'max_length' in the 'attribute' block"
    assert third == "Unknown declaration 'allow_nill?' in the 'argument' block"
  end

  test "unknown inline options have UTF-16 ranges on each key" do
    source = """
    spark 1
    resource SparkDiagnostics.InlineOptions do
      storage embedded
      attributes do
        attribute :title, :string, description: "café 🍊", requred: true,
          :"allow_nill?": false
        attribute :payload, :map, default: %{arbitrary: true}
      end
    end
    """

    assert [
             %{
               file: "inline.spark",
               line: 5,
               column: 55,
               end_column: 62,
               severity: :error,
               message: "Unknown option 'requred' on the 'attribute' declaration"
             },
             %{
               file: "inline.spark",
               line: 6,
               column: 6,
               end_column: 20,
               severity: :error,
               message: "Unknown option 'allow_nill?' on the 'attribute' declaration"
             }
           ] = Diagnostics.check([{"inline.spark", source}])
  end

  test "type constraint diagnostics underline inline, block, and nested array keys" do
    source = """
    spark 1
    alias Ash.Type.String, as: Text

    new_type SparkDiagnostics.Label subtype_of: :string, constraints: [trim_whitespace?: true]

    resource SparkDiagnostics.Constrained do
      storage embedded
      attributes do
        uuid_v7_primary_key :id, constraints: [strcit?: true]
        attribute :name, Text do
          constraints min_lenght: 2
        end
        attribute :matrix, {:array, {:array, :string}},
          constraints: [items: [items: [max_lenght: 3]]]
        attribute :labels, {:array, :string},
          constraints: [min_length: 1, items: [min_length: 2]]
      end
      actions do
        action :render, :string, constraints: [length_countt: :bytes]
      end
    end
    """

    diagnostics = Diagnostics.check([{"constraints.spark", source}])

    expected = [
      {4, "trim_whitespace?", "new_type"},
      {9, "strcit?", "uuid_v7_primary_key"},
      {11, "min_lenght", "attribute"},
      {14, "max_lenght", "attribute"},
      {19, "length_countt", "action"}
    ]

    assert length(diagnostics) == length(expected)

    for {diagnostic, {line, key, declaration}} <- Enum.zip(diagnostics, expected) do
      {column, size} = :binary.match(Enum.at(String.split(source, "\n"), line - 1), key)

      assert diagnostic.line == line
      assert diagnostic.column == column
      assert diagnostic.end_column == column + size
      assert diagnostic.severity == :error

      assert diagnostic.message ==
               "Unknown constraint '#{key}' on the '#{declaration}' declaration"
    end
  end

  test "nested type diagnostics underline each invalid field, arm or bound option" do
    source = """
    spark 1
    alias Ash.Type.String, as: Text
    resource SparkDiagnostics.Composite do
      storage embedded
      attributes do
        attribute :fields, {:array, :map},
          constraints: [items: [fields: [name: [type: Text, constraints: [min_lenght: 2]]]]]
        attribute :choice, :union do
          constraints types: [number: [type: :integer, constraints: [minimum: 0]]]
        end
        attribute :dates, :range,
          constraints: [inner_type: :date, lower: [requird?: true]]
      end
    end
    """

    diagnostics = Diagnostics.check([{"nested_constraints.spark", source}])
    lines = String.split(source, "\n")

    assert Enum.map(diagnostics, fn diagnostic ->
             token =
               lines
               |> Enum.at(diagnostic.line - 1)
               |> binary_part(diagnostic.column, diagnostic.end_column - diagnostic.column)

             {diagnostic.line, diagnostic.severity, token, diagnostic.message}
           end) == [
             {7, :error, "min_lenght",
              "Unknown constraint 'min_lenght' on the 'attribute' declaration"},
             {9, :error, "minimum",
              "Unknown constraint 'minimum' on the 'attribute' declaration"},
             {12, :error, "requird?",
              "Unknown constraint 'requird?' on the 'attribute' declaration"}
           ]
  end

  defmodule CompiledConstraintType do
    use Ash.Type.NewType, subtype_of: :integer
  end

  test "source declarations supply constraints before compilation and override compiled types" do
    types = """
    spark 1
    new_type #{inspect(CompiledConstraintType)} subtype_of: :string
    new_type SparkDiagnostics.Title subtype_of: #{inspect(CompiledConstraintType)}
    enum SparkDiagnostics.State values: [:draft, :published]
    """

    resource = """
    spark 1
    alias SparkDiagnostics.Title, as: Caption
    resource SparkDiagnostics.SourceTypes do
      storage embedded
      attributes do
        attribute :title, Caption, constraints: [min_length: 2, min: 3]
        attribute :titles, {:array, Caption}, constraints: [items: [max_lenght: 8]]
        attribute :state, SparkDiagnostics.State, constraints: [one_of: [:draft]]
      end
    end
    """

    diagnostics = Diagnostics.check([{"uses.spark", resource}, {"types.spark", types}])

    assert Enum.map(diagnostics, &{&1.line, &1.message}) == [
             {6, "Unknown constraint 'min' on the 'attribute' declaration"},
             {7, "Unknown constraint 'max_lenght' on the 'attribute' declaration"},
             {8, "Unknown constraint 'one_of' on the 'attribute' declaration"}
           ]

    for {diagnostic, key} <- Enum.zip(diagnostics, ["min:", "max_lenght", "one_of"]) do
      line = Enum.at(String.split(resource, "\n"), diagnostic.line - 1)
      {column, _} = :binary.match(line, key)

      assert diagnostic.file == "uses.spark"
      assert diagnostic.column == column
      assert diagnostic.end_column == column + byte_size(String.trim_trailing(key, ":"))
    end
  end

  test "unknown options in comma-separated attribute options highlight each key" do
    source = """
    spark 1
    resource SparkDiagnostics.KeywordOptions do
      storage embedded
      attributes do
        attribute :title, :string, description: "café 🍊", requred: true,
          :"allow_nill?": false
        attribute :payload, :string, constraints: [min_length: 1]
      end
      actions do
        read :titled do
          filter [title: "hello"]
        end
      end
    end
    """

    assert [
             %{
               line: 5,
               column: 55,
               end_column: 62,
               severity: :error,
               message: "Unknown option 'requred' on the 'attribute' declaration"
             },
             %{
               line: 6,
               column: 6,
               end_column: 20,
               severity: :error,
               message: "Unknown option 'allow_nill?' on the 'attribute' declaration"
             }
           ] = Diagnostics.check([{"keyword_options.spark", source}])
  end

  test "an unknown option highlights its key when an optional positional argument is omitted" do
    source = """
    spark 1
    resource SparkDiagnostics.OptionalArgument do
      storage embedded
      actions do
        action :greet, descripton: "hello"
      end
    end
    """

    assert [
             %{
               line: 5,
               column: 19,
               end_column: 29,
               message: "Unknown option 'descripton' on the 'action' declaration"
             }
           ] = Diagnostics.check([{"optional_argument.spark", source}])
  end

  test "an unknown declaration in an action block highlights its name" do
    source = """
    spark 1
    resource SparkDiagnostics.KeywordBlock do
      storage embedded
      actions do
        action :greet do
          descripton "hello"
        end
      end
    end
    """

    assert [
             %{
               line: 6,
               column: 6,
               end_column: 16,
               message: "Unknown declaration 'descripton' in the 'action' block"
             }
           ] = Diagnostics.check([{"keyword_block.spark", source}])
  end

  test "an invalid inline option after an action return type retains its key range" do
    source = """
    spark 1
    resource SparkDiagnostics.KeywordBlockSuffix do
      storage embedded
      actions do
        action :title, :string, pubic?: true
      end
    end
    """

    assert [
             %{
               line: 5,
               column: 28,
               end_column: 34,
               message: "Unknown option 'pubic?' on the 'action' declaration"
             }
           ] = Diagnostics.check([{"keyword_suffix.spark", source}])
  end

  test "inline section options highlight the first option and require a block" do
    source = """
    spark 1
    domain SparkDiagnostics.ExecutionOptions do
      execution trace_name: "audit", timout: 1500
    end
    """

    assert [
             %{
               line: 3,
               column: 12,
               end_column: 22,
               message: "write the 'execution' section as a 'do' and 'end' block"
             }
           ] = Diagnostics.check([{"section_list.spark", source}])
  end

  test "module and named section blocks require bare declarations with do and end" do
    for {source, line, marker, message} <- [
          {"spark 1\nresource SparkDiagnostics.BlockStyle {\n  storage embedded\n}\n", 2, "{",
           "write resource blocks with 'do' and 'end'"},
          {"spark 1\nresource SparkDiagnostics.BlockStyle do\n  storage embedded\n  attributes {}\nend\n",
           4, "{", "write attributes blocks with 'do' and 'end'"},
          {"spark 1\nresource SparkDiagnostics.BlockStyle do\n  storage embedded\n  attributes() do\n  end\nend\n",
           4, "(", "write attributes declarations without parentheses"},
          {"spark 1\nresource SparkDiagnostics.BlockStyle do\n  storage embedded\n  attributes do: attribute :title, :string\nend\n",
           4, "do", "write attributes blocks with 'do' and 'end'"},
          {"spark 1\ndomain SparkDiagnostics.BlockStyle do\n  execution [timeout: 1500]\nend\n",
           3, "[", "write the 'execution' section as a 'do' and 'end' block"}
        ] do
      {offset, length} =
        source |> String.split("\n") |> Enum.at(line - 1) |> :binary.match(marker)

      column = offset
      end_column = column + length

      assert [%{line: ^line, column: ^column, end_column: ^end_column, message: ^message}] =
               Diagnostics.check([{"block_style.spark", source}])
    end
  end

  test "known section setters are bare, including imported extension schemas" do
    source = """
    spark 1
    resource SparkDiagnostics.SectionSetters do
      storage embedded
      resource do
        description("Catalog")
      end
      catalog do
        queries do
          limit(2)
        end
      end
      validations do
        validate present(:title)
      end
      attributes do
        attribute :title, :string
      end
    end
    """

    options = [extensions: [resource: [CatalogExtension]]]

    assert [
             %{line: 5, column: 15, end_column: 16, message: description},
             %{line: 9, column: 11, end_column: 12, message: limit}
           ] = Diagnostics.check([{"setters.spark", source}], options)

    assert description == "write the 'description' option without parentheses"
    assert limit == "write the 'limit' option without parentheses"

    assert_raise CompileError, ~r/write the 'description' option without parentheses/, fn ->
      Ash.SparkFile.compile!([{"setters.spark", source}], options)
    end

    edited =
      source
      |> String.replace(~s|description("Catalog")|, ~s|description "Catalog"|)
      |> String.replace("limit(2)", "limit 2")

    assert [] = Diagnostics.check([{"setters.spark", edited}], options)
  end

  test "attribute declarations require comma-separated options or a do block" do
    for {declaration, message} <- [
          {~s|attribute(:title, :string, [public?: true]) do allow_nil? false end|,
           "write attribute declarations without parentheses"},
          {~s|attribute(:title, :string)|, "write attribute declarations without parentheses"},
          {~s|attribute :title :string|, "separate attribute arguments with commas"},
          {~s|attribute :title, :string, [public?: true]|,
           "write attribute options as comma-separated keywords"},
          {~s|attribute :title, :string, do: public? true|,
           "write attribute blocks with 'do' and 'end'"},
          {~s|attribute :title, :string, public?: true do allow_nil? false end|,
           "put attribute options inside the 'do' block"}
        ] do
      source = """
      spark 1
      resource SparkDiagnostics.AttributeStyle do
        storage embedded
        attributes do
          #{declaration}
        end
      end
      """

      assert [%{line: 5, severity: :error, message: ^message}] =
               Diagnostics.check([{"attribute_style.spark", source}])
    end
  end

  test "relationship style errors point to the offending token" do
    prefix = """
    spark 1
    resource SparkDiagnostics.RelationshipStyle do
      storage embedded
      relationships do
    """

    for name <- ~w(belongs_to has_one has_many many_to_many),
        {entry, marker, message} <- [
          {"#{name}(:related, Example.Related)", "(",
           "write #{name} declarations without parentheses"},
          {"#{name} :related Example.Related", "Example.Related",
           "separate #{name} arguments with commas"},
          {"#{name} :related, Example.Related, [description: \"Notes\"]", "[",
           "write #{name} options as comma-separated keywords"},
          {"#{name} :related, Example.Related, description: \"Notes\" do end", "do",
           "put #{name} options inside the 'do' block"}
        ] do
      line = "    " <> entry
      {column, size} = :binary.match(line, marker)
      end_column = column + size
      source = prefix <> line <> "\n  end\nend\n"

      assert [%{line: 5, column: ^column, end_column: ^end_column, message: ^message}] =
               Diagnostics.check([{"relationship_style.spark", source}])
    end
  end

  test "action and calculation arguments follow the same declaration syntax" do
    prefix = """
    spark 1
    resource SparkDiagnostics.ArgumentStyle do
      storage embedded
    """

    for owner <- [
          "  actions do\n    create :create do\n",
          "  calculations do\n    calculate :label, :string, expr(arg(:label)) do\n"
        ],
        {entry, marker, message} <- [
          {"argument(:label, :string)", "(", "write argument declarations without parentheses"},
          {"argument :label :string", ":string", "separate argument arguments with commas"},
          {"argument :label, :string, [allow_nil?: false]", "[",
           "write argument options as comma-separated keywords"},
          {"argument :label, :string, allow_nil?: false do end", "do",
           "put argument options inside the 'do' block"},
          {"argument :label, :string do allow_nil?(false) end", "(",
           "write the 'allow_nil?' option without parentheses"}
        ] do
      line = "      " <> entry
      {column, size} = :binary.match(line, marker)
      end_column = column + size
      source = prefix <> owner <> line <> "\n    end\n  end\nend\n"

      assert [%{line: 6, column: ^column, end_column: ^end_column, message: ^message}] =
               Diagnostics.check([{"argument_style.spark", source}])
    end
  end

  test "native Ash actions require bare declarations and do blocks" do
    prefix = """
    spark 1
    resource SparkDiagnostics.ActionStyle do
      storage embedded
      actions do
    """

    for name <- ~w(action read create update destroy),
        {entry, marker, message} <- [
          {"#{name}(:run)", "(", "write #{name} declarations without parentheses"},
          {"#{name} :run, [description: \"Run\"]", "[",
           "write #{name} options as comma-separated keywords"},
          {"#{name} :run, description: \"Run\" do end", "do",
           "put #{name} options inside the 'do' block"}
        ] do
      line = "    " <> entry
      {column, size} = :binary.match(line, marker)
      end_column = column + size
      source = prefix <> line <> "\n  end\nend\n"

      assert [%{line: 5, column: ^column, end_column: ^end_column, message: ^message}] =
               Diagnostics.check([{"action_style.spark", source}])
    end

    source = prefix <> "    create :publish accepts [:title]\n  end\nend\n"

    assert [
             %{
               line: 5,
               column: 20,
               end_column: 27,
               message: "write create options as comma-separated keywords"
             }
           ] = Diagnostics.check([{"action_style.spark", source}])
  end

  test "calculations and identities require bare declarations with comma-separated options" do
    prefix = "spark 1\nresource SparkDiagnostics.ComputedFields do\n  storage embedded\n"

    for {section, entry, marker, message} <- [
          {"calculations", "calculate(:score, :integer, expr(1))", "(",
           "write calculate declarations without parentheses"},
          {"calculations", "calculate :score, :integer, [public?: true]", "[",
           "write calculate options as comma-separated keywords"},
          {"calculations", "calculate :score, :integer, expr(1), public?: true do end", "do",
           "put calculate options inside the 'do' block"},
          {"identities", "identity(:name, [:title])", "(",
           "write identity declarations without parentheses"},
          {"identities", "identity :name, [:title], [nils_distinct?: false]", "[nils_distinct?",
           "write identity options as comma-separated keywords"}
        ] do
      line = "    " <> entry
      {column, _} = :binary.match(line, marker)
      end_column = column + if(marker == "do", do: 2, else: 1)
      source = prefix <> "  #{section} do\n" <> line <> "\n  end\nend\n"

      assert [%{line: 5, column: ^column, end_column: ^end_column, message: ^message}] =
               Diagnostics.check([{"computed_fields.spark", source}])
    end
  end

  test "resource aggregate syntax errors highlight the declaration, option, or join filter" do
    prefix = """
    spark 1
    resource SparkDiagnostics.AggregateStyle do
      storage embedded
      aggregates do
    """

    for {entry, marker, message} <- [
          {"count(:total, :comments)", "(", "write count declarations without parentheses"},
          {"first :latest, :comments, :title, [public?: true]", "[",
           "write first options as comma-separated keywords"},
          {"exists :any, :comments, public?: true do end", "do",
           "put exists options inside the 'do' block"},
          {"list :titles, :comments, :title do public?(true) end", "(",
           "write the 'public?' option without parentheses"},
          {"count :total, [:comments, :author] do join_filter([:comments], expr(true)) end", "(",
           "write join_filter declarations without parentheses"},
          {"count :total, :comments do sort [:title] end", "sort",
           "Unknown declaration 'sort' in the 'count' block"}
        ] do
      line = "    " <> entry
      {column, size} = :binary.match(line, marker)
      end_column = column + size
      source = prefix <> line <> "\n  end\nend\n"

      assert [%{line: 5, column: ^column, end_column: ^end_column, message: ^message}] =
               Diagnostics.check([{"aggregate_style.spark", source}])
    end
  end

  test "policy and action entries use bare declarations around parenthesized helpers" do
    prefix = "spark 1\nresource SparkDiagnostics.PolicyStyle do\n  storage embedded\n"

    for {scope, entry, marker, message} <- [
          {"policies", "policy(action_type(:read)) do authorize_if always() end", "(",
           "write policy declarations without parentheses"},
          {"policies", "policy do authorize_if(always()) end", "(",
           "write authorize_if declarations without parentheses"},
          {"policies", "policy action_type(:read) do description(\"Readers\") end", "(\"Readers",
           "write the 'description' option without parentheses"},
          {"field_policies", "field_policy(:title) do forbid_if always() end", "(",
           "write field_policy declarations without parentheses"},
          {"actions do\n    create :post", "validate(present(:title))", "(",
           "write validate declarations without parentheses"},
          {"actions do\n    create :post", "change(relate_actor(:author))", "(",
           "write change declarations without parentheses"},
          {"actions do\n    read :search", "prepare(build(sort: [:title]))", "(",
           "write prepare declarations without parentheses"}
        ] do
      nested? = String.contains?(scope, "\n")
      indent = if nested?, do: "      ", else: "    "
      line = indent <> entry
      {column, _} = :binary.match(line, marker)
      end_column = column + 1
      line_number = if nested?, do: 6, else: 5
      footer = if nested?, do: "\n    end\n  end\nend\n", else: "\n  end\nend\n"
      source = prefix <> "  " <> scope <> " do\n" <> line <> footer

      assert [%{line: ^line_number, column: ^column, end_column: ^end_column, message: ^message}] =
               Diagnostics.check([{"policy_style.spark", source}])
    end
  end

  test "data layer conflicts keep the exact section and independent diagnostics" do
    resources = """
    spark 1
    resource SparkDiagnostics.LayerConflict.Post do
      domain SparkDiagnostics.LayerConflict
      STORAGE
      mnesia do
        table :posts
      end
      attributes do
        foobar :title, :string
      end
    end
    """

    fragments = """
    spark 1
    fragment SparkDiagnostics.LayerConflict.Settings for resource do
      use_options data_layer: Ash.DataLayer.Ets
    end
    """

    for storage <- [
          "storage ets",
          "use_options fragments: [SparkDiagnostics.LayerConflict.Settings]"
        ] do
      source = String.replace(resources, "STORAGE", storage)

      assert [
               %{file: "layer.spark", line: 5, column: 2, end_column: 8, message: conflict},
               %{file: "layer.spark", line: 9, column: 4, message: unknown}
             ] = Diagnostics.check([{"layer.spark", source}, {"settings.spark", fragments}])

      assert conflict =~ "conflicting data_layer options"
      assert conflict =~ "Ash.DataLayer.Ets"
      assert conflict =~ "Ash.DataLayer.Mnesia"
      assert unknown == "Unknown declaration 'foobar' in the 'attributes' section"
    end
  end

  test "duplicate data layer ownership points to the conflicting fragment attachment" do
    sources = """
    spark 1
    fragment SparkDiagnostics.LayerOwnership.First for resource do
      use_options data_layer: Ash.DataLayer.Ets
    end
    fragment SparkDiagnostics.LayerOwnership.Nested for resource do
      use_options fragments: [SparkDiagnostics.LayerOwnership.Second]
    end
    fragment SparkDiagnostics.LayerOwnership.Second for resource do
      use_options data_layer: Ash.DataLayer.Mnesia
    end
    """

    for {options, message} <- [
          {"""
           storage ets
           use_options fragments: [SparkDiagnostics.LayerOwnership.First]
           """,
           "data_layer is selected by both this declaration (Ash.DataLayer.Ets) and SparkDiagnostics.LayerOwnership.First (Ash.DataLayer.Ets)"},
          {"""
           use_options fragments: [SparkDiagnostics.LayerOwnership.First]
           use_options fragments: [SparkDiagnostics.LayerOwnership.Nested]
           """,
           "data_layer is selected by both SparkDiagnostics.LayerOwnership.First (Ash.DataLayer.Ets) and SparkDiagnostics.LayerOwnership.Second (Ash.DataLayer.Mnesia)"}
        ] do
      resource =
        "spark 1\nresource SparkDiagnostics.LayerOwnership.Post do\n  domain SparkDiagnostics.LayerOwnership\n" <>
          options <> "attributes do\n  foobar :title, :string\nend\nend\n"

      source_files = [{"ownership.spark", resource}, {"fragments.spark", sources}]

      assert [
               %{file: "ownership.spark", line: 5, column: 12, end_column: 21, message: ^message},
               %{file: "ownership.spark", line: 7, column: 2, message: unknown}
             ] = Diagnostics.check(source_files)

      assert unknown == "Unknown declaration 'foobar' in the 'attributes' section"

      assert_raise CompileError, ~r/data_layer is selected by both/, fn ->
        Ash.SparkFile.compile!(source_files)
      end
    end
  end

  test "invalid static policy paths and read actions point to their individual checks" do
    source = """
    spark 1
    alias Ash.Policy.Check.Builtins, as: Checks

    resource SparkDiagnostics.PolicyPath.Account do
      domain SparkDiagnostics.PolicyPath
      attributes do uuid_primary_key :id end
      actions do
        defaults [:read]
        read :private_read do
          argument :token, :string, allow_nil?: false
        end
      end
    end

    resource SparkDiagnostics.PolicyPath.Post do
      domain SparkDiagnostics.PolicyPath
      attributes do uuid_primary_key :id end
      relationships do belongs_to :account, SparkDiagnostics.PolicyPath.Account end
      policies do
        policy [can_read(:account), Checks.relates_to_actor_via([:account, :missing])] do
          authorize_if can_read(:account, action: :typo)
          authorize_if can_read(:account, action: :private_read)
        end
      end
    end
    """

    diagnostics = Diagnostics.check([{"policy_paths.spark", source}])

    assert [
             %{line: 20, column: 32, message: relationship},
             %{line: 21, column: 19, message: action},
             %{line: 22, column: 19, message: required}
           ] = diagnostics

    assert relationship =~ "unknown relationship :missing on SparkDiagnostics.PolicyPath.Account"
    assert action =~ "no read action :typo on SparkDiagnostics.PolicyPath.Account"
    assert required =~ "read action :private_read requires arguments"
  end

  test "action_is warns on misspelled actions and respects resources sharing a fragment" do
    source = """
    spark 1
    alias Ash.Resource.Validation.Builtins, as: Checks

    fragment SparkDiagnostics.ValidationActions.Checks for resource do
      validations do
        validate Checks.action_is([:publish, :publsh]), on: [:update]
      end
    end

    resource SparkDiagnostics.ValidationActions.Post do
      domain SparkDiagnostics.ValidationActions
      storage ets
      use_options fragments: [SparkDiagnostics.ValidationActions.Checks]

      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end

      actions do
        defaults [:read]
        update :publish do
          change set_attribute(:title, "Published"), where: [action_is(:pbulish)]
        end
      end
    end

    resource SparkDiagnostics.ValidationActions.Note do
      domain SparkDiagnostics.ValidationActions
      storage ets
      use_options fragments: [SparkDiagnostics.ValidationActions.Checks]
      attributes do uuid_primary_key :id end
      actions do
        defaults [:read]
        update :edit do end
      end
    end
    """

    diagnostics =
      Diagnostics.check([{"validation_actions.spark", source}]) |> Enum.sort_by(& &1.line)

    lines = String.split(source, "\n")

    assert Enum.map(diagnostics, fn diagnostic ->
             assert diagnostic.file == "validation_actions.spark"
             assert diagnostic.severity == :warning
             line = Enum.at(lines, diagnostic.line - 1)
             binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)
           end) == [":publsh", ":pbulish"]

    assert Enum.map(diagnostics, & &1.message) == [
             "action_is: no action :publsh on the resource using this check",
             "action_is: no action :pbulish on the resource using this check"
           ]

    resource = SparkDiagnostics.ValidationActions.Post
    post = Ash.Seed.seed!(resource, %{title: "Draft"})
    assert %{title: "Draft"} = Ash.update!(post, %{}, action: :publish)

    corrected = String.replace(source, ":pbulish", ":publish")
    assert [%{message: message}] = Diagnostics.check([{"validation_actions.spark", corrected}])
    assert message =~ ":publsh"
    assert %{title: "Published"} = Ash.update!(post, %{}, action: :publish)
  end

  test "policy selection and loading checks report the unknown field at its path segment" do
    source = """
    spark 1
    alias Ash.Policy.Check.Builtins, as: Checks

    resource SparkDiagnostics.PolicyFields.Post do
      domain SparkDiagnostics.PolicyFields
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      actions do defaults [:read] end
      relationships do has_many :comments, SparkDiagnostics.PolicyFields.Comment end
      policies do
        policy always() do
          forbid_if selecting(:title)
          forbid_if selecting(:titl)
          forbid_if Checks.loading([:comments, :body])
          forbid_if Checks.loading([:comments, :bdy])
          forbid_if loading([:commnts, :body])
          authorize_if always()
        end
      end
    end

    resource SparkDiagnostics.PolicyFields.Comment do
      domain SparkDiagnostics.PolicyFields
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :post_id, :uuid
        attribute :body, :string
      end
      actions do defaults [:read] end
    end
    """

    diagnostics = Diagnostics.check([{"policy_fields.spark", source}])
    lines = String.split(source, "\n")

    assert Enum.map(diagnostics, fn diagnostic ->
             assert diagnostic.file == "policy_fields.spark"
             assert diagnostic.severity == :error
             line = Enum.at(lines, diagnostic.line - 1)
             binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)
           end) == [":titl", ":bdy", ":commnts"]

    assert Enum.map(diagnostics, & &1.message) == [
             "selecting: unknown field :titl on SparkDiagnostics.PolicyFields.Post",
             "loading: unknown field :bdy on SparkDiagnostics.PolicyFields.Comment",
             "loading: unknown field :commnts on SparkDiagnostics.PolicyFields.Post"
           ]
  end

  test "loading locates unknown fields inside an embedded attribute" do
    source = """
    spark 1
    resource SparkDiagnostics.EmbeddedPolicies.Address do
      storage embedded
      attributes do attribute :zip, :string end
    end

    new_type SparkDiagnostics.EmbeddedPolicies.AddressType do
      subtype_of SparkDiagnostics.EmbeddedPolicies.Address
    end

    resource SparkDiagnostics.EmbeddedPolicies.Post do
      domain SparkDiagnostics.EmbeddedPolicies
      storage ets

      attributes do
        uuid_primary_key :id
        attribute :address, SparkDiagnostics.EmbeddedPolicies.Address
        attribute :history, {:array, SparkDiagnostics.EmbeddedPolicies.AddressType}
      end

      actions do defaults [:read] end

      policies do
        policy always() do
          forbid_if loading([:address, :zip])
          forbid_if loading([:address, :zipcode])
          forbid_if loading([:history, :zpi])
          authorize_if always()
        end
      end
    end
    """

    diagnostics = Diagnostics.check([{"embedded_policy_fields.spark", source}])
    lines = String.split(source, "\n")

    assert Enum.map(diagnostics, fn diagnostic ->
             assert diagnostic.file == "embedded_policy_fields.spark"
             assert diagnostic.severity == :error
             line = Enum.at(lines, diagnostic.line - 1)
             binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)
           end) == [":zipcode", ":zpi"]

    assert Enum.map(diagnostics, & &1.message) == [
             "loading: unknown field :zipcode on SparkDiagnostics.EmbeddedPolicies.Address",
             "loading: unknown field :zpi on SparkDiagnostics.EmbeddedPolicies.Address"
           ]
  end

  test "policy relationship checks underline unknown names and reject non-belongs_to targets" do
    source = """
    spark 1
    alias Ash.Policy.Check.Builtins, as: Checks
    domain SparkDiagnostics.PolicyRelationships do
      policies do
        policy resource(SparkDiagnostics.PolicyRelationships.Post) do
          authorize_if relating_to_actor(:author)
          authorize_if Checks.relating_to_actor(:review)
          authorize_if relating_to_actor(:auther)
          authorize_if changing_relationship(:review)
          authorize_if changing_relationship(:missing)
          authorize_if changing_relationships([:review, :unknown])
        end
      end
    end

    resource SparkDiagnostics.PolicyRelationships.Post do
      domain SparkDiagnostics.PolicyRelationships
      storage ets
      attributes do uuid_primary_key :id end
      actions do defaults [:read] end
      policies do policy always() do authorize_if always() end end
      relationships do
        belongs_to :author, SparkDiagnostics.PolicyRelationships.User
        has_one :review, SparkDiagnostics.PolicyRelationships.User, destination_attribute: :id
      end
    end

    resource SparkDiagnostics.PolicyRelationships.User do
      domain SparkDiagnostics.PolicyRelationships
      storage ets
      attributes do uuid_primary_key :id end
      actions do defaults [:read] end
      policies do policy always() do authorize_if always() end end
    end
    """

    diagnostics = Diagnostics.check([{"policy_relationships.spark", source}])
    lines = String.split(source, "\n")

    assert Enum.map(diagnostics, fn diagnostic ->
             assert diagnostic.file == "policy_relationships.spark"
             assert diagnostic.severity == :error
             line = Enum.at(lines, diagnostic.line - 1)
             binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)
           end) == [":review", ":auther", ":missing", ":unknown"]

    assert [type, typo, single, list] = Enum.map(diagnostics, & &1.message)
    assert type =~ "relating_to_actor: relationship :review"
    assert type =~ "must be a belongs_to relationship"
    assert typo =~ "relating_to_actor: unknown relationship :auther"
    assert single =~ "changing_relationship: unknown relationship :missing"
    assert list =~ "changing_relationships: unknown relationship :unknown"
  end

  test "invalid action types point to each argument and preserve independent native warnings" do
    source = """
    spark 1
    alias Ash.Policy.Check.Builtins, as: Checks
    resource SparkDiagnostics.ActionTypes.Post do
      domain SparkDiagnostics.ActionTypes
      storage ets
      attributes do uuid_primary_key :id end
      actions do defaults [:read] end
      policies do
        policy Checks.action_type([
          :read,
          :reed,
          :publsh,
          42
        ]) do
          authorize_if action_type(:creat)
        end
      end
    end
    """

    ready = """
    spark 1
    resource SparkDiagnostics.ActionTypes.Ready do
      domain SparkDiagnostics.ActionTypes
      storage ets
      attributes do uuid_primary_key :id end
      actions do
        read :list do
          primary? true
          argument :page, :integer
        end
      end
    end
    """

    sources = [{"action_types.spark", source}, {"ready.spark", ready}]
    {errors, warnings} = Enum.split_with(Diagnostics.check(sources), &(&1.severity == :error))

    assert Enum.map(errors, fn diagnostic ->
             assert diagnostic.file == "action_types.spark"
             text = Enum.at(String.split(source, "\n"), diagnostic.line - 1)

             token =
               binary_part(text, diagnostic.column, diagnostic.end_column - diagnostic.column)

             {token, diagnostic.message}
           end) == [
             {":reed", "Invalid action type: :reed"},
             {":publsh", "Invalid action type: :publsh"},
             {"42", "Invalid action type: 42"},
             {":creat", "Invalid action type: :creat"}
           ]

    assert [%{file: "ready.spark", severity: :warning, message: message}] = warnings
    assert message =~ "has arguments"

    assert_raise CompileError, ~r/Invalid action type: :reed/, fn ->
      Ash.SparkFile.compile!(sources)
    end
  end

  test "domain policies accept actions defined on any applicable resource and locate unknown names" do
    source = """
    spark 1
    domain SparkDiagnostics.DomainActions do
      policies do
        policy action([:publish, :write, :publsh]) do
          authorize_if always()
        end
        policy resource([SparkDiagnostics.DomainActions.Post, SparkDiagnostics.DomainActions.Note]) do
          authorize_if just_created_with_action(:publish)
          authorize_if just_created_with_action(:writ)
        end
      end
    end
    resource SparkDiagnostics.DomainActions.Post do
      domain SparkDiagnostics.DomainActions
      storage ets
      attributes do uuid_primary_key :id end
      actions do create :publish do end end
      policies do policy always() do authorize_if always() end end
    end
    resource SparkDiagnostics.DomainActions.Note do
      domain SparkDiagnostics.DomainActions
      storage ets
      attributes do uuid_primary_key :id end
      actions do create :write do end end
      policies do policy always() do authorize_if always() end end
    end
    """

    diagnostics = Diagnostics.check([{"domain_actions.spark", source}]) |> Enum.sort_by(& &1.line)

    assert Enum.map(diagnostics, fn diagnostic ->
             assert diagnostic.severity == :error
             text = Enum.at(String.split(source, "\n"), diagnostic.line - 1)
             binary_part(text, diagnostic.column, diagnostic.end_column - diagnostic.column)
           end) == [":publsh", ":writ"]

    assert Enum.map(diagnostics, & &1.message) == [
             "action: no action :publsh on SparkDiagnostics.DomainActions",
             "just_created_with_action: no create action :writ on SparkDiagnostics.DomainActions"
           ]
  end

  test "policy reference diagnostics underline unknown source relationships and create actions" do
    source = """
    spark 1
    resource SparkDiagnostics.PolicyRefs.Account do
      domain SparkDiagnostics.PolicyRefs
      storage ets
      attributes do uuid_primary_key :id end
      relationships do has_many :posts, SparkDiagnostics.PolicyRefs.Post end
    end
    resource SparkDiagnostics.PolicyRefs.Post do
      domain SparkDiagnostics.PolicyRefs
      storage ets
      attributes do uuid_primary_key :id end
      relationships do belongs_to :account, SparkDiagnostics.PolicyRefs.Account end
      actions do
        defaults [:read, :create]
        update :retitle do end
      end
      policies do
        policy always() do
          authorize_if accessing_from(SparkDiagnostics.PolicyRefs.Account, :post)
          authorize_if accessing_from(SparkDiagnostics.PolicyRefs.Missing, :posts)
          authorize_if just_created_with_action(:retitle)
          authorize_if just_created_with_action(:create)
        end
      end
    end
    """

    diagnostics = Diagnostics.check([{"policy_refs.spark", source}]) |> Enum.sort_by(& &1.line)

    assert Enum.map(diagnostics, fn diagnostic ->
             assert diagnostic.severity == :error
             text = Enum.at(String.split(source, "\n"), diagnostic.line - 1)
             binary_part(text, diagnostic.column, diagnostic.end_column - diagnostic.column)
           end) == [":post", "SparkDiagnostics.PolicyRefs.Missing", ":retitle"]

    assert Enum.map(diagnostics, & &1.message) == [
             "accessing_from: unknown relationship :post on SparkDiagnostics.PolicyRefs.Account",
             "accessing_from: unknown resource SparkDiagnostics.PolicyRefs.Missing",
             "just_created_with_action: no create action :retitle on SparkDiagnostics.PolicyRefs.Post"
           ]
  end

  test "signal_in underlines unknown signal modules and names across policy scopes" do
    source = """
    spark 1
    signals SparkDiagnostics.PolicySignals.Events do
      signals do signal :started end
    end
    domain SparkDiagnostics.PolicySignals do
      policies do
        policy always() do
          authorize_if signal_in(SparkDiagnostics.PolicySignals.Events, :startd)
        end
      end
    end
    resource SparkDiagnostics.PolicySignals.Listener do
      domain SparkDiagnostics.PolicySignals
      storage ets
      attributes do uuid_primary_key :id end
      policies do
        policy always() do
          authorize_if Ash.Policy.Check.Builtins.signal_in(SparkDiagnostics.PolicySignals.Missing, :started)
          authorize_if signal_in(SparkDiagnostics.PolicySignals.Events, :started)
        end
      end
    end
    """

    diagnostics =
      Diagnostics.check([{"signal_policy.spark", source}])
      |> Enum.sort_by(& &1.line)

    assert Enum.map(diagnostics, fn diagnostic ->
             assert diagnostic.severity == :error
             text = Enum.at(String.split(source, "\n"), diagnostic.line - 1)
             binary_part(text, diagnostic.column, diagnostic.end_column - diagnostic.column)
           end) == [":startd", "SparkDiagnostics.PolicySignals.Missing"]

    assert Enum.map(diagnostics, & &1.message) == [
             "signal_in: unknown signal :startd in SparkDiagnostics.PolicySignals.Events",
             "signal_in: unknown signal module SparkDiagnostics.PolicySignals.Missing"
           ]
  end

  test "policy fragment diagnostics use each consuming resource and point to the shared source" do
    fragments = """
    spark 1
    fragment SparkDiagnostics.SharedPolicy.Wrapper for resource do
      use_options fragments: [SparkDiagnostics.SharedPolicy.Checks]
    end
    fragment SparkDiagnostics.SharedPolicy.Checks for resource do
      policies do
        policy always() do
          authorize_if can_read(:account)
        end
      end
    end
    """

    resources = """
    spark 1
    resource SparkDiagnostics.SharedPolicy.Account do
      domain SparkDiagnostics.SharedPolicy
      attributes do uuid_primary_key :id end
      actions do defaults [:read] end
    end
    resource SparkDiagnostics.SharedPolicy.Valid do
      domain SparkDiagnostics.SharedPolicy
      use_options fragments: [SparkDiagnostics.SharedPolicy.Wrapper, SparkDiagnostics.SharedPolicy.Checks]
      attributes do uuid_primary_key :id end
      relationships do belongs_to :account, SparkDiagnostics.SharedPolicy.Account end
    end
    resource SparkDiagnostics.SharedPolicy.Invalid do
      domain SparkDiagnostics.SharedPolicy
      use_options fragments: [SparkDiagnostics.SharedPolicy.Wrapper]
      attributes do uuid_primary_key :id end
    end
    """

    assert [%{file: "shared_policy.spark", line: 8, column: 19, message: message}] =
             Diagnostics.check([
               {"consumers.spark", resources},
               {"shared_policy.spark", fragments}
             ])

    assert message =~ "unknown relationship :account on SparkDiagnostics.SharedPolicy.Invalid"
    assert message =~ "applied to SparkDiagnostics.SharedPolicy.Invalid"
  end

  test "domain policy diagnostics follow positive resource conditions through groups and fragments" do
    source = """
    spark 1
    domain SparkDiagnostics.DomainPolicy do
      use_options fragments: [SparkDiagnostics.DomainPolicy.Shared]
      policies do
        policy resource(SparkDiagnostics.DomainPolicy.Post) do
          authorize_if can_read(:account)
        end
        policy resource(SparkDiagnostics.DomainPolicy.Other) do
          authorize_if can_read(:account)
        end
      end
    end

    resource SparkDiagnostics.DomainPolicy.Account do
      domain SparkDiagnostics.DomainPolicy
      use_options authorizers: [Ash.Policy.Authorizer]
      attributes do uuid_primary_key :id end
      actions do defaults [:read] end
    end
    resource SparkDiagnostics.DomainPolicy.Post do
      domain SparkDiagnostics.DomainPolicy
      use_options authorizers: [Ash.Policy.Authorizer]
      attributes do uuid_primary_key :id end
      relationships do belongs_to :account, SparkDiagnostics.DomainPolicy.Account end
    end
    resource SparkDiagnostics.DomainPolicy.Other do
      domain SparkDiagnostics.DomainPolicy
      use_options authorizers: [Ash.Policy.Authorizer]
      attributes do uuid_primary_key :id end
    end
    """

    fragment = """
    spark 1
    alias Ash.Policy.Check.Builtins, as: Checks
    fragment SparkDiagnostics.DomainPolicy.Shared for domain do
      policies do
        policy_group Checks.resource([SparkDiagnostics.DomainPolicy.Post, SparkDiagnostics.DomainPolicy.Other]) do
          policy resource(SparkDiagnostics.DomainPolicy.Post) do
            authorize_if can_read(:account, action: :typo)
          end
        end
      end
    end
    """

    assert [
             %{file: "domain.spark", line: 9, message: relationship},
             %{file: "domain_fragment.spark", line: 7, message: action}
           ] =
             Diagnostics.check([{"domain.spark", source}, {"domain_fragment.spark", fragment}])

    assert relationship =~ "unknown relationship :account on SparkDiagnostics.DomainPolicy.Other"
    assert action =~ "no read action :typo on SparkDiagnostics.DomainPolicy.Account"
    assert action =~ "applied to SparkDiagnostics.DomainPolicy.Post"
  end

  test "host calls in declarations direct authors to named bindings" do
    source = """
    spark 1
    resource SparkDiagnostics.HostValues do
      storage embedded
      attributes do
        attribute :title, :string, default: to_string(123)
        attribute :body, :string, default: String.upcase("draft")
        to_string(456)
      end
    end
    """

    assert [
             %{line: 5, column: 40, end_column: 49, message: first},
             %{line: 6, column: 39, end_column: 52, message: second},
             %{line: 7, column: 4, end_column: 13, message: third}
           ] = Diagnostics.check([{"host_values.spark", source}])

    assert first =~ "'to_string'"
    assert second =~ "'String.upcase'"
    assert third =~ "'to_string'"
    assert Enum.all?([first, second, third], &String.contains?(&1, "implementation(name)"))

    assert_raise CompileError, ~r/refer to it with implementation\(name\)/, fn ->
      Ash.SparkFile.compile!([{"host_values.spark", source}])
    end
  end

  test "resource directives use bare syntax and helper calls use parentheses" do
    prefix = "spark 1\nresource SparkDiagnostics.CallStyle do\n"

    for {body, line_number, marker, message} <- [
          {"  domain(Example.Blog)\n  storage embedded\n", 3, "(",
           "write domain declarations without parentheses"},
          {"  storage(embedded)\n", 3, "(", "write storage declarations without parentheses"},
          {"  storage embedded\n  attributes do\n    timestamps\n  end\n", 5, "timestamps",
           "write the 'timestamps' helper call with parentheses"},
          {"  storage embedded\n  policies do\n    policy always do end\n  end\n", 5, "always",
           "write the 'always' helper call with parentheses"},
          {"  storage embedded\n  actions do\n    create :post do\n      validate present :title\n    end\n  end\n",
           6, "present", "write the 'present' helper call with parentheses"},
          {"  storage embedded\n  actions do\n    create :post do\n      change set_attribute(:title, arg :title)\n    end\n  end\n",
           6, "arg", "write the 'arg' helper call with parentheses"}
        ] do
      source = prefix <> body <> "end\n"
      line = source |> String.split("\n") |> Enum.at(line_number - 1)
      {column, length} = :binary.match(line, marker)
      end_column = column + length

      assert [%{line: ^line_number, column: ^column, end_column: ^end_column, message: ^message}] =
               Diagnostics.check([{"call_style.spark", source}])
    end
  end

  test "nested domain interfaces highlight the exact invalid transform option" do
    source = """
    spark 1
    domain SparkDiagnostics.Interface do
      resources do
        resource SparkDiagnostics.Interface.Post do
          define :publish do
            custom_input :input, :map do
              transform tos: :title
            end
          end
        end
      end
    end
    """

    assert [
             %{
               line: 7,
               column: 20,
               end_column: 23,
               message: "Unknown option 'tos' on the 'transform' declaration"
             }
           ] = Diagnostics.check([{"interface.spark", source}])
  end

  test "signals and pipelines diagnose declarations at their native nesting level" do
    source = """
    spark 1
    resource SparkDiagnostics.Workflow do
      storage embedded
      pipelines do
        pipeline(:stamp) do validate present(:title) end
      end
    end
    """

    assert [%{line: 5, column: 12, message: "write pipeline declarations without parentheses"}] =
             Diagnostics.check([{"workflow.spark", source}])

    source = """
    spark 1
    resource SparkDiagnostics.Workflow do
      storage embedded
      signals_in do
        from SparkDiagnostics.Events do
          on :published, :record, batchy?: true
        end
      end
    end
    """

    assert [
             %{
               line: 6,
               column: 30,
               end_column: 37,
               message: "Unknown option 'batchy?' on the 'on' declaration"
             }
           ] = Diagnostics.check([{"workflow.spark", source}])
  end

  test "legacy attribute shorthands report equivalent native Ash declarations" do
    source = """
    spark 1
    resource SparkDiagnostics.LegacyFields do
      storage embedded
      attributes do
        id uuid primary_key
        title string required
        published boolean
      end
    end
    """

    assert [
             %{line: 5, column: 4, end_column: 6, message: primary_key},
             %{line: 6, column: 4, end_column: 9, message: required},
             %{line: 7, column: 4, end_column: 13, message: optional}
           ] = Diagnostics.check([{"legacy_fields.spark", source}])

    assert primary_key == "write an explicit Ash attribute declaration: uuid_primary_key :id"

    assert required ==
             "write an explicit Ash attribute declaration: attribute :title, :string, public?: true, allow_nil?: false"

    assert optional ==
             "write an explicit Ash attribute declaration: attribute :published, :boolean, public?: true"

    assert_raise CompileError, ~r/write an explicit Ash attribute declaration/, fn ->
      Ash.SparkFile.compile!([{"legacy_fields.spark", source}])
    end
  end

  test "typed fields, metadata, and short-form attributes use bare declarations" do
    for {source, line, marker, message} <- [
          {"typed_struct Example.Payload do\n  typed_struct do\n    field(:label, :string)\n  end\nend",
           4, "(", "write field declarations without parentheses"},
          {"resource Example.Post do\n  storage embedded\n  attributes do\n    uuid_v7_primary_key(:id)\n  end\nend",
           5, "(", "write uuid_v7_primary_key declarations without parentheses"},
          {"resource Example.Post do\n  storage embedded\n  attributes do\n    update_timestamp :edited do public?(true) end\n  end\nend",
           5, "(", "write the 'public?' option without parentheses"},
          {"resource Example.Post do\n  storage embedded\n  actions do\n    create :publish do\n      metadata :label, :string, [allow_nil?: false]\n    end\n  end\nend",
           6, "[", "write metadata options as comma-separated keywords"}
        ] do
      source = "spark 1\n" <> source
      {column, size} = :binary.match(Enum.at(String.split(source, "\n"), line - 1), marker)
      end_column = column + size

      assert [%{line: ^line, column: ^column, end_column: ^end_column, message: ^message}] =
               Diagnostics.check([{"typed_entry.spark", source}])
    end
  end

  test "read and PubSub declarations report their noncanonical syntax at the token" do
    for {scope, entry, marker, message} <- [
          {"actions do\n    read :list", "filter([title: \"Hello\"])", "(",
           "write filter declarations without parentheses"},
          {"actions do\n    read :list", "pagination(offset?: true)", "(",
           "write pagination declarations without parentheses"},
          {"actions do\n    read :list", "pagination keyset?: true do end", "do",
           "put pagination options inside the 'do' block"},
          {"pub_sub", "publish(:create, \"created\")", "(",
           "write publish declarations without parentheses"},
          {"pub_sub", "publish_all :create, [\"created\", :id], [public?: true]", "[public?",
           "write publish_all options as comma-separated keywords"}
        ] do
      nested? = String.contains?(scope, "\n")
      line = if(nested?, do: "      ", else: "    ") <> entry
      {column, _} = :binary.match(line, marker)
      end_column = column + if(marker == "do", do: 2, else: 1)
      line_number = if nested?, do: 6, else: 5
      footer = if nested?, do: "\n    end\n  end\nend\n", else: "\n  end\nend\n"

      source =
        "spark 1\nresource SparkDiagnostics.Publication do\n  storage embedded\n  " <>
          scope <> " do\n" <> line <> footer

      assert [%{line: ^line_number, column: ^column, end_column: ^end_column, message: ^message}] =
               Diagnostics.check([{"publication.spark", source}])
    end
  end

  test "signal diagnostics target names in emit and on across source files" do
    definitions = """
    spark 1
    signals SparkDiagnostics.Events do
      use_options fragments: [SparkDiagnostics.OtherEvents]
      signals do signal :published end
    end

    fragment SparkDiagnostics.OtherEvents for signals do
      signals do signal :edited end
    end
    """

    uses = """
    spark 1
    alias SparkDiagnostics.Events, as: Events
    resource SparkDiagnostics.Subscriber do
      storage embedded
      actions do
        create :save do
          emit Events, :"públished"
          emit Events, :edited
        end
      end
      signals_in do
        from Events do
          on :unknown, :save
          on :published, :save
        end
      end
    end
    """

    assert [
             %{
               line: 7,
               column: 19,
               end_column: 31,
               message: "Unknown signal 'públished' in 'SparkDiagnostics.Events'"
             },
             %{
               line: 13,
               column: 9,
               end_column: 17,
               message: "Unknown signal 'unknown' in 'SparkDiagnostics.Events'"
             }
           ] =
             Diagnostics.check([{"uses.spark", uses}, {"signals.spark", definitions}])
  end

  defmodule SignalExtension do
    @signal Ash.Signals.Dsl.sections() |> List.first() |> Map.fetch!(:entities) |> List.first()
    @patch %Spark.Dsl.Patch.AddEntity{
      section_path: [:signals],
      entity: %{@signal | name: :external_signal}
    }

    use Spark.Dsl.Extension, dsl_patches: [@patch]
  end

  test "signal references supplied by an extension go through native verification" do
    source = """
    spark 1
    signals SparkDiagnostics.ExtendedSignals do
      signals do
        external_signal :published
      end
    end

    resource SparkDiagnostics.ExtendedEmitter do
      storage embedded
      actions do
        create :save do
          emit SparkDiagnostics.ExtendedSignals, :published
        end
      end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.ExtendedSignals,
            SparkDiagnostics.ExtendedEmitter,
            Ash.Signals.Registry.index_module(SparkDiagnostics.ExtendedSignals)
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [] =
             Diagnostics.check([{"extended_signal.spark", source}],
               extensions: [signals: [SignalExtension]]
             )
  end

  test "emit phase mismatches point to the supplied phase or the emit when omitted" do
    signals = """
    spark 1
    signals SparkDiagnostics.SignalPhases.Events do
      use_options fragments: [SparkDiagnostics.SignalPhases.Definitions]
    end
    fragment SparkDiagnostics.SignalPhases.Definitions for signals do
      signals do
        signal :queued, phase: :after_transaction
      end
    end
    """

    source = """
    spark 1
    resource SparkDiagnostics.SignalPhases.Post do
      domain SparkDiagnostics.SignalPhases
      storage ets
      attributes do uuid_primary_key :id end
      actions do
        create :inline do
          emit SparkDiagnostics.SignalPhases.Events, :queued, phase: :before_action
        end
        create :block do
          emit SparkDiagnostics.SignalPhases.Events, :queued do
            phase :before_action
          end
        end
        create :implicit do
          emit SparkDiagnostics.SignalPhases.Events, :queued
        end
      end
    end
    """

    diagnostics = Diagnostics.check([{"events.spark", signals}, {"post.spark", source}])

    tokens =
      for diagnostic <- diagnostics do
        assert diagnostic.file == "post.spark"
        assert diagnostic.severity == :error
        assert diagnostic.message =~ "requires phase: :after_transaction"
        line = Enum.at(String.split(source, "\n"), diagnostic.line - 1)
        binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)
      end

    assert tokens == [":before_action", ":before_action", "emit"]
  end

  test "dynamic emissions underline the conflicting inline option or setter" do
    source = """
    spark 1
    signals SparkDiagnostics.DynamicEmit.Events do
      signals do signal :published end
    end
    resource SparkDiagnostics.DynamicEmit.Post do
      domain SparkDiagnostics.DynamicEmit
      storage ets
      attributes do uuid_primary_key :id end
      actions do
        create :conflict do
          $emit
        end
        create :allowed do
          emit SparkDiagnostics.DynamicEmit.Events, :published, dynamic?: true,
            fields: [], values: [], where: []
        end
      end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.DynamicEmit,
            SparkDiagnostics.DynamicEmit.Events,
            SparkDiagnostics.DynamicEmit.Events.Published,
            Ash.Signals.Registry.index_module(SparkDiagnostics.DynamicEmit.Events),
            SparkDiagnostics.DynamicEmit.Post
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    emit = "emit SparkDiagnostics.DynamicEmit.Events, :published"

    for {options, token} <- [
          {", dynamic?: true, fields: [:id]", "fields"},
          {" do\n      dynamic? true\n      values [id: 1]\n    end", "values"},
          {", dynamic?: true, where: [attribute_equals(:id, nil)]", "where"}
        ] do
      input = String.replace(source, "$emit", emit <> options)

      assert [%{severity: :warning} = item] =
               Diagnostics.check([{"dynamic_emit.spark", input}])

      assert item.message =~ "can't be used with"
      assert item.message =~ "dynamic?: true"
      line = input |> String.split("\n") |> Enum.at(item.line - 1)
      assert binary_part(line, item.column, item.end_column - item.column) == token
    end
  end

  test "invalid previous signal values locate the native warning in inline emit options" do
    for {action, field, token, expected} <- [
          {"create", "title", "previous", "only for update and destroy actions"},
          {"update", "missing", ":missing", "is not an attribute of the resource"}
        ] do
      resource = "SparkDiagnostics.Previous#{String.capitalize(action)}"
      signals = resource <> ".Events"

      source = """
      spark 1
      signals #{signals} do
        signals do
          signal :edited do
            phase :after_action
            argument :old_title, :string
          end
        end
      end
      resource #{resource} do
        storage embedded
        attributes do attribute :title, :string end
        actions do
          #{action} :edit do
            emit #{signals}, :edited, values: [old_title: previous(:#{field})]
          end
        end
      end
      """

      on_exit(fn ->
        for name <- [resource, signals], module = Module.concat([name]) do
          :code.purge(module)
          :code.delete(module)
        end
      end)

      assert [
               %{
                 file: "previous.spark",
                 line: 15,
                 column: first,
                 end_column: last,
                 severity: :warning,
                 message: message
               }
             ] =
               Task.await(Task.async(fn -> Diagnostics.check([{"previous.spark", source}]) end))

      line = source |> String.split("\n") |> Enum.at(14)
      assert binary_part(line, first, last - first) == token
      assert message =~ expected
    end
  end

  test "native listener mapping warnings point to the field in an inherited listener" do
    resource = """
    spark 1
    signals SparkDiagnostics.ListenerWarning.Events do
      signals do
        signal :renamed do argument :old_title, :string end
      end
    end
    resource SparkDiagnostics.ListenerWarning.Log do
      storage embedded
      use_options fragments: [SparkDiagnostics.ListenerWarning.Handlers]
      attributes do attribute :title, :string end
      actions do create :record do accept [:title] end end
    end
    """

    fragment = """
    spark 1
    alias SparkDiagnostics.ListenerWarning.Events, as: Events
    fragment SparkDiagnostics.ListenerWarning.Handlers for resource do
      signals_in do
        from Events do
          on :renamed, :invalid, action: :record, inputs: [title: :unknown_field]
        end
      end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.ListenerWarning.Events,
            Ash.Signals.Registry.index_module(SparkDiagnostics.ListenerWarning.Events),
            SparkDiagnostics.ListenerWarning.Handlers,
            SparkDiagnostics.ListenerWarning.Log
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [
             %{
               file: "handlers.spark",
               line: 6,
               column: 62,
               end_column: 76,
               severity: :warning,
               message: message
             }
           ] = Diagnostics.check([{"log.spark", resource}, {"handlers.spark", fragment}])

    assert message =~ ":unknown_field"
  end

  test "native listener warnings locate action options, duplicate names, and deliveries" do
    for {{declaration, token, expected}, index} <-
          Enum.with_index([
            {"on :edited, :handler, action: :missing", ":missing", "No action named"},
            {"on :edited, :missing", ":missing", "defaults to the listener's name"},
            {"on :edited, :handler do\n        action :lookup\n      end", ":lookup",
             "listeners cannot be read actions"},
            {"on :edited, :store, read_action: :record", ":record", "is not a read action"},
            {"on :edited, :record, read_action: :lookup", "read_action",
             "is only for update and destroy actions"},
            {"on :edited, :store do\n        read_action :record\n      end", ":record",
             "is not a read action"},
            {"on :edited, :notify, argument: :missing", ":missing", "must accept an argument"},
            {"on :edited, :notify do\n        argument :missing\n      end", ":missing",
             "must accept an argument"},
            {"on :edited, :notify", ":notify", "must accept an argument"},
            {"on :edited, :notify, argument: :event, batch?: true", "batch?", "must be an array"},
            {"on :edited, :record, delivery: String.Chars", "String.Chars", "does not implement"},
            {"on :edited, :record do\n        delivery String.Chars\n      end", "String.Chars",
             "does not implement"},
            {"on :edited, :record, delivery: #{inspect(RejectingSignalDelivery)}", "delivery",
             "Unsupported delivery configuration"},
            {"on :edited, :record\n      on :edited, :record", ":record",
             "Listener names must be unique"}
          ]) do
      namespace = "SparkDiagnostics.ListenerActions#{index}"
      signals = Module.concat([namespace, "Events"])
      resource = Module.concat([namespace, "Post"])
      fragment = Module.concat([namespace, "Handlers"])

      source = """
      spark 1
      signals #{inspect(signals)} do
        signals do signal :edited end
      end
      resource #{inspect(resource)} do
        storage embedded
        use_options fragments: [#{inspect(fragment)}]
        actions do
          create :record
          update :store
          read :lookup

          action :notify do
            argument :event, :term
          end
        end
      end
      """

      handlers = """
      spark 1
      fragment #{inspect(fragment)} for resource do
        signals_in do
          from #{inspect(signals)} do
            #{declaration}
          end
        end
      end
      """

      on_exit(fn ->
        for module <- [signals, Ash.Signals.Registry.index_module(signals), resource, fragment] do
          :code.purge(module)
          :code.delete(module)
        end
      end)

      assert [%{file: "handlers.spark", severity: :warning} = warning] =
               Diagnostics.check([{"resource.spark", source}, {"handlers.spark", handlers}])

      assert warning.message =~ expected

      if expected == "Listener names must be unique" do
        assert warning.line == 6
      end

      line = handlers |> String.split("\n") |> Enum.at(warning.line - 1)
      assert binary_part(line, warning.column, warning.end_column - warning.column) == token
    end
  end

  test "generic signal mappings warn on undeclared typed result fields in a fragment" do
    source = """
    spark 1
    typed_struct SparkDiagnostics.SignalResult.Report do
      typed_struct do field :title, :string end
    end
    signals SparkDiagnostics.SignalResult.Events do
      signals do signal :published do argument :headline, :string end end
    end
    resource SparkDiagnostics.SignalResult.Post do
      storage embedded
      use_options fragments: [SparkDiagnostics.SignalResult.Emitters]
    end
    """

    fragment = """
    spark 1
    fragment SparkDiagnostics.SignalResult.Emitters for resource do
      actions do
        action :publish, SparkDiagnostics.SignalResult.Report do
          emit SparkDiagnostics.SignalResult.Events, :published, fields: [headline: :titel]
        end
        action :preview, :map do
          constraints [fields: [title: [type: :string]]]
          emit SparkDiagnostics.SignalResult.Events, :published do
            fields [{:headline, :tilte}]
          end
        end
        action :dynamic, :map do
          emit SparkDiagnostics.SignalResult.Events, :published, fields: [headline: :from_host]
        end
        action :valid, SparkDiagnostics.SignalResult.Report do
          emit SparkDiagnostics.SignalResult.Events, :published, fields: [headline: :title]
        end
      end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.SignalResult.Report,
            SparkDiagnostics.SignalResult.Events,
            SparkDiagnostics.SignalResult.Events.Published,
            Ash.Signals.Registry.index_module(SparkDiagnostics.SignalResult.Events),
            SparkDiagnostics.SignalResult.Emitters,
            SparkDiagnostics.SignalResult.Post
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    diagnostics = Diagnostics.check([{"post.spark", source}, {"emitters.spark", fragment}])

    assert [
             %{file: "emitters.spark", line: 5, severity: :warning} = typed,
             %{file: "emitters.spark", line: 10, severity: :warning} = constrained
           ] = Enum.sort_by(diagnostics, & &1.line)

    for {warning, token, action} <- [
          {typed, ":titel", ":publish"},
          {constrained, ":tilte", ":preview"}
        ] do
      line = fragment |> String.split("\n") |> Enum.at(warning.line - 1)
      assert binary_part(line, warning.column, warning.end_column - warning.column) == token
      assert warning.message =~ "return type of action #{action}"
    end
  end

  test "native emit mapping warnings distinguish payload keys from resource fields" do
    source = """
    spark 1
    signals SparkDiagnostics.EmitMappings.Events do
      signals do
        signal :published do
          argument :title, :string
          argument :body, :string
        end
      end
    end
    resource SparkDiagnostics.EmitMappings.Post do
      domain SparkDiagnostics.EmitMappings
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      actions do
        create :publish do
          emit SparkDiagnostics.EmitMappings.Events, :published MAP
        end
      end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.EmitMappings,
            SparkDiagnostics.EmitMappings.Events,
            SparkDiagnostics.EmitMappings.Events.Published,
            Ash.Signals.Registry.index_module(SparkDiagnostics.EmitMappings.Events),
            SparkDiagnostics.EmitMappings.Post
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    for {mapping, token, message} <- [
          {~s|, values: [title: "🧭", typo: "body"]|, "typo", "has no field with that name"},
          {", fields: [:title, {:body, :wrong_field}]", ":wrong_field", "is not an attribute"},
          {"do\n        fields [:title, wrong_key: :title]\n      end", "wrong_key",
           "has no field with that name"}
        ] do
      source = String.replace(source, " MAP", " " <> mapping)

      assert [%{file: "emit_mapping.spark", severity: :warning} = warning] =
               Diagnostics.check([{"emit_mapping.spark", source}])

      assert warning.message =~ message

      line = source |> String.split("\n") |> Enum.at(warning.line - 1)
      {first, length} = :binary.match(line, token)
      assert warning.column == Ash.SparkFile.Parser.utf16_length(binary_part(line, 0, first))
      assert warning.end_column == warning.column + length
    end
  end

  test "literal signal values use Ash payload constraints and leave templates for runtime" do
    source = """
    spark 1
    signals SparkDiagnostics.TypedPayload.Events do
      signals do
        signal :published do
          argument :count, :integer, allow_nil?: false, constraints: [min: 1]
          argument :label, :string, allow_nil?: false
        end
      end
    end
    resource SparkDiagnostics.TypedPayload.Post do
      domain SparkDiagnostics.TypedPayload
      storage ets
      @empty nil
      attributes do uuid_primary_key :id end
      actions do
        create :publish do
          emit SparkDiagnostics.TypedPayload.Events, :published,
            values: [count: 0, label: @empty]
        end
        create :coerced do
          emit SparkDiagnostics.TypedPayload.Events, :published,
            values: [count: "2", label: "ok"]
        end
        create :dynamic do
          argument :count, :integer
          emit SparkDiagnostics.TypedPayload.Events, :published,
            values: [count: arg(:count), label: actor(:name)]
        end
      end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.TypedPayload,
            SparkDiagnostics.TypedPayload.Events,
            SparkDiagnostics.TypedPayload.Events.Published,
            Ash.Signals.Registry.index_module(SparkDiagnostics.TypedPayload.Events),
            SparkDiagnostics.TypedPayload.Post
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [count, label] =
             Diagnostics.check([{"typed_signal.spark", source}]) |> Enum.sort_by(& &1.column)

    for {warning, token, expected} <- [
          {count, "0", "must be greater than or equal to 1"},
          {label, "@empty", "value must not be nil"}
        ] do
      assert warning.severity == :warning
      assert warning.message =~ expected
      line = source |> String.split("\n") |> Enum.at(warning.line - 1)
      assert binary_part(line, warning.column, warning.end_column - warning.column) == token
    end
  end

  test "previous signal values report the helper or its field argument" do
    template = """
    spark 1
    signals SparkDiagnostics.PreviousSignal.Events do
      signals do
        signal :renamed do
          argument :title, :string
          argument :old_title, :string
        end
      end
    end

    resource SparkDiagnostics.PreviousSignal.Post do
      domain SparkDiagnostics.PreviousSignal
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      actions do
        ACTION :rename do
          emit SparkDiagnostics.PreviousSignal.Events, :renamed OPTIONS
        end
      end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.PreviousSignal,
            SparkDiagnostics.PreviousSignal.Events,
            SparkDiagnostics.PreviousSignal.Events.Renamed,
            Ash.Signals.Registry.index_module(SparkDiagnostics.PreviousSignal.Events),
            SparkDiagnostics.PreviousSignal.Post
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    for {action, options, token, reason} <- [
          {"update", ~s|, values: [title: "🧭", old_title: previous(:titl)]|, ":titl",
           "is not an attribute of the resource"},
          {"destroy", " do\n        values [old_title: previous(\n          :titl)]\n      end",
           ":titl", "is not an attribute of the resource"},
          {"create", ", values: [old_title: previous(:title)]", "previous",
           "only for update and destroy actions"}
        ] do
      source = template |> String.replace("ACTION", action) |> String.replace(" OPTIONS", options)

      assert [%{severity: :warning, file: "previous_signal.spark"} = warning] =
               Diagnostics.check([{"previous_signal.spark", source}])

      assert warning.message =~ reason
      line = source |> String.split("\n") |> Enum.at(warning.line - 1)
      {first, length} = :binary.match(line, token)
      assert warning.column == Ash.SparkFile.Parser.utf16_length(binary_part(line, 0, first))
      assert warning.end_column == warning.column + length
    end
  end

  test "unknown setters in section blocks retain their ranges" do
    source = """
    spark 1
    resource SparkDiagnostics.InlineSection do
      domain SparkDiagnostics
      storage ets
      ets do
        privte? true
        privatte? false
      end
    end
    """

    assert [
             %{
               line: 6,
               column: 4,
               end_column: 11,
               message: "Unknown declaration 'privte?' in the 'ets' section"
             },
             %{
               line: 7,
               column: 4,
               end_column: 13,
               message: "Unknown declaration 'privatte?' in the 'ets' section"
             }
           ] = Diagnostics.check([{"section.spark", source}])
  end

  test "a missing GraphQL extension is reported alongside other section errors" do
    source = """
    spark 1
    resource SparkDiagnostics.GraphqlPost do
      storage embedded
      graphql do type :post end
      attributes do
        attribute :title, :string, pubic?: true
        attribute :content, :string, requred?: false
      end
    end
    """

    expected = [
      %{
        line: 4,
        column: 2,
        end_column: 9,
        severity: :error,
        message: "unknown resource section 'graphql'"
      },
      %{
        line: 6,
        column: 31,
        message: "Unknown option 'pubic?' on the 'attribute' declaration"
      },
      %{
        line: 7,
        column: 33,
        message: "Unknown option 'requred?' on the 'attribute' declaration"
      }
    ]

    actual = Diagnostics.check([{"graphql.spark", source}])
    assert length(actual) == length(expected)

    for {diagnostic, fields} <- Enum.zip(actual, expected) do
      assert Map.take(diagnostic, Map.keys(fields)) == fields
    end
  end

  defmodule LocalGraphql do
    @graphql %Spark.Dsl.Section{name: :graphql, schema: [local_type: [type: :atom]]}
    @catalog %Spark.Dsl.Section{name: :catalog_index, schema: [enabled?: [type: :boolean]]}
    use Spark.Dsl.Extension, sections: [@graphql, @catalog]
  end

  defmodule AlternateGraphql do
    @graphql %Spark.Dsl.Section{name: :graphql, schema: [remote_type: [type: :atom]]}
    use Spark.Dsl.Extension, sections: [@graphql]
  end

  test "the selected extension owns its sections and their editor schemas" do
    source = """
    spark 1
    resource SparkDiagnostics.LocalGraphql do
      storage embedded
      graphql do
        local_type :post
      end
      catalog_index do enabled? true end
    end
    """

    extensions = [resource: [LocalGraphql, AlternateGraphql]]
    generated = Ash.SparkFile.compile!([{"local_graphql.spark", source}], extensions: extensions)
    assert generated =~ "extensions: Ash.SparkFile.DiagnosticsTest.LocalGraphql"
    refute generated =~ "AshGraphql.Resource"

    assert [] = Diagnostics.check([{"local_graphql.spark", source}], extensions: extensions)

    invalid = String.replace(source, "local_type", "remote_type")

    assert [%{line: 5, message: "Unknown declaration 'remote_type' in the 'graphql' section"}] =
             Diagnostics.check([{"local_graphql.spark", invalid}], extensions: extensions)

    [prefix, _rest] = String.split(source, "local_type", parts: 2)

    labels =
      prefix
      |> Ash.SparkFile.Completion.items(extensions, %{}, fn -> [] end, source)
      |> Enum.map(& &1.label)

    assert labels == ["local_type"]
  end

  test "completion resolves providers selected by fragments across source files" do
    consumer = """
    spark 1
    resource SparkDiagnostics.FragmentGraphql do
      storage embedded
      use_options fragments: [SparkDiagnostics.GraphqlAttachment]
      graphql do
        local_type :post
      end
    end

    fragment SparkDiagnostics.GraphqlAttachment for resource do
      use_options fragments: [SparkDiagnostics.GraphqlBase]
      graphql do
        local_type :default_post
      end
    end
    """

    provider = """
    spark 1
    fragment SparkDiagnostics.GraphqlBase for resource do
      catalog_index do enabled? true end
    end
    """

    extensions = [resource: [LocalGraphql, AlternateGraphql]]
    sources = [{"consumer.spark", consumer}, {"provider.spark", provider}]
    assert [] = Diagnostics.check(sources, extensions: extensions)

    [prefix, _rest] = String.split(consumer, "local_type", parts: 2)

    labels =
      prefix
      |> Ash.SparkFile.Completion.items(extensions, %{}, fn -> [provider] end, consumer)
      |> Enum.map(& &1.label)

    assert labels == ["local_type"]
  end

  test "extension diagnostics resolve declarations at their exact schema path" do
    source = """
    spark 1
    resource SparkDiagnostics.Catalog do
      storage embedded
      policies do
        policy always() do
          authorize_if always()
        end
      end
      catalog do
        policies do
        end
        queries do
          policy always()
          limit 2
        end
      end
    end
    """

    assert [
             %{
               line: 9,
               column: 2,
               end_column: 9,
               message: "unknown resource section 'catalog'"
             }
           ] = Diagnostics.check([{"catalog.spark", source}])

    assert [
             %{
               line: 10,
               column: 4,
               end_column: 12,
               message: "Unknown declaration 'policies' in the 'catalog' section"
             },
             %{
               line: 13,
               column: 6,
               end_column: 12,
               message: "Unknown declaration 'policy' in the 'queries' section"
             }
           ] =
             Diagnostics.check([{"catalog.spark", source}],
               extensions: [resource: [CatalogExtension]]
             )

    prefix = "spark 1\nresource SparkDiagnostics.Catalog do\n  catalog do\n    queries do\n      "

    labels =
      prefix
      |> Ash.SparkFile.Completion.items(resource: [CatalogExtension])
      |> Enum.map(& &1.label)

    assert "limit" in labels
    refute "policy" in labels
    refute "policies" in labels
  end

  test "dotted declaration paths report the equivalent list form" do
    source = """
    spark 1
    resource SparkDiagnostics.Paths do
      storage embedded

      relationships do
        has_many :tags, Example.Tag, through: links.tag
        has_many :labels, Example.Label do
          through tags.label
        end
      end

      aggregates do
        count :total, links.tag
        count :filtered, [:links, :tag] do
          join_filter links.tag, expr(true)
        end
      end
    end
    """

    assert [{6, links}, {8, tags}, {13, links}, {15, links}] =
             for(
               %{line: line, message: message} <- Diagnostics.check([{"paths.spark", source}]),
               do: {line, message}
             )

    assert links == "write the relationship path as a list, for example [:links, :tag]"
    assert tags == "write the relationship path as a list, for example [:tags, :label]"
  end

  test "schema setters report incorrect arity in core and extension blocks" do
    source = """
    spark 1
    resource SparkDiagnostics.SetterArity do
      storage embedded
      resource do
        description
      end
      attributes do
        attribute :title, :string do
          public? true, false
        end
      end
      catalog do
        queries do
          limit 2, 3
        end
      end
    end
    """

    core_errors = [
      {5, 4, 15, "Option 'description' in the 'resource' section expects one value, got 0"},
      {9, 6, 13, "Option 'public?' in the 'attribute' block expects one value, got 2"}
    ]

    check = fn options ->
      [{"setter_arity.spark", source}]
      |> Diagnostics.check(options)
      |> Enum.map(&{&1.line, &1.column, &1.end_column, &1.message})
    end

    assert check.([]) ==
             core_errors ++ [{12, 2, 9, "unknown resource section 'catalog'"}]

    assert check.(extensions: [resource: [CatalogExtension]]) ==
             core_errors ++
               [{14, 6, 11, "Option 'limit' in the 'queries' section expects one value, got 2"}]

    edited =
      source
      |> String.replace("description\n", ~s|description "A catalog"\n|)
      |> String.replace("public? true, false", "public? true")
      |> String.replace("limit 2, 3", "limit 2")

    assert [] =
             Diagnostics.check([{"setter_arity.spark", edited}],
               extensions: [resource: [CatalogExtension]]
             )
  end

  test "top-level library entities validate their own options and nested declarations" do
    source = """
    spark 1
    reactor SparkDiagnostics.Step do
      step :find, asyncs?: true
      step :save do
        accept [:title]
      end
    end
    """

    assert [
             %{
               line: 3,
               column: 14,
               end_column: 21,
               message: "Unknown option 'asyncs?' on the 'step' declaration"
             },
             %{
               line: 5,
               column: 4,
               end_column: 10,
               message: "Unknown declaration 'accept' in the 'step' block"
             }
           ] = Diagnostics.check([{"step.spark", source}])
  end

  test "entity names and type aliases require a leading colon" do
    for {declaration, name} <- [
          {"attribute title, :string", "title"},
          {"attribute :title, string", "string"},
          {"attribute :values, {:array, integer}", "integer"},
          {"uuid_primary_key key", "key"}
        ] do
      source = """
      spark 1
      resource SparkDiagnostics.ExplicitAtoms do
        storage embedded
        attributes do
          #{declaration}
        end
      end
      """

      assert [%{line: 5, message: message}] =
               Diagnostics.check([{"explicit_atoms.spark", source}])

      assert message =~ "write declaration atoms with a leading colon, for example :#{name}"
    end
  end

  test "native Ash errors point back to the affected Spark entry" do
    source = """
    spark 1

    resource SparkDiagnostics.BadType do
      storage embedded
      attributes do
        attribute :title, :string; attribute :label, :not_a_real_type
      end
    end
    """

    assert [
             %{
               file: "invalid_type.spark",
               line: 6,
               column: 31,
               end_column: 40,
               severity: :error,
               message: message
             }
           ] = Diagnostics.check([{"invalid_type.spark", source}])

    assert message =~ ":not_a_real_type"
  end

  test "expression calculations report unknown functions at their call site" do
    source = """
    spark 1
    resource SparkDiagnostics.CalculationCall do
      storage embedded
      attributes do attribute :title, :string end
      calculations do
        calculate :similarity, :float, expr(jaro_distance(title, "Edition"))
        calculate :broken, :string, expr(unknown_format(title))
      end
    end
    """

    on_exit(fn ->
      :code.purge(SparkDiagnostics.CalculationCall)
      :code.delete(SparkDiagnostics.CalculationCall)
    end)

    line = source |> String.split("\n") |> Enum.at(6)
    {column, length} = :binary.match(line, "unknown_format")
    end_column = column + length

    assert [
             %{
               file: "calculation_call.spark",
               line: 7,
               column: ^column,
               end_column: ^end_column,
               severity: :error,
               message: message
             }
           ] = Diagnostics.check([{"calculation_call.spark", source}])

    assert message =~ "No such function unknown_format"
  end

  test "expression completion uses the same configured functions as native Ash" do
    previous = Application.fetch_env(:ash, :custom_expressions)
    Application.put_env(:ash, :custom_expressions, [HasText])

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:ash, :custom_expressions, value)
        :error -> Application.delete_env(:ash, :custom_expressions)
      end
    end)

    prefix = """
    spark 1
    resource SparkDiagnostics.CalculationCompletion do
      storage embedded
      attributes do attribute :title, :string end
      calculations do
    """

    items = Ash.SparkFile.Completion.items(prefix <> "    calculate :named, :boolean, expr(")

    assert %{
             insertText: "jaro_distance($0)",
             insertTextFormat: 2,
             detail: "jaro_distance(:string, :string)"
           } = Enum.find(items, &(&1.label == "jaro_distance"))

    assert Enum.any?(items, &(&1.label == "title"))
    refute Enum.any?(items, &(&1.label == "has_text"))
    refute Enum.any?(Ash.SparkFile.Completion.items(prefix), &(&1.label == "jaro_distance"))
  end

  test "custom expression signature and data-layer errors underline the authored call" do
    embedded = """
    spark 1
    resource SparkDiagnostics.CustomSignatures do
      storage embedded
      attributes do attribute :title, :string end
      calculations do
        calculate :missing, :float, expr(jaro_distance(title))
        calculate :extra, :float, expr(jaro_distance(title, "Edition", "Ignored"))
        calculate :wrong, :float, expr(jaro_distance(title, %{sample: "Edition"}))
      end
    end
    """

    mnesia = """
    spark 1
    resource SparkDiagnostics.CustomLayer do
      domain SparkDiagnostics.CustomLayer.Domain
      storage mnesia
      attributes do uuid_primary_key :id end
      calculations do
        calculate :similarity, :float, expr(jaro_distance("Original", "Edition"))
      end
    end
    """

    sources = [{"arguments.spark", embedded}, {"layer.spark", mnesia}]
    diagnostics = Diagnostics.check(sources)

    assert Enum.map(diagnostics, &{&1.file, &1.line, &1.severity}) == [
             {"arguments.spark", 6, :error},
             {"arguments.spark", 7, :error},
             {"arguments.spark", 8, :error},
             {"layer.spark", 7, :error}
           ]

    for diagnostic <- diagnostics do
      {_file, text} = List.keyfind(sources, diagnostic.file, 0)
      line = Enum.at(String.split(text, "\n"), diagnostic.line - 1)

      assert binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column) ==
               "jaro_distance"
    end

    {argument_errors, [layer_error]} = Enum.split(diagnostics, 3)
    assert Enum.all?(argument_errors, &String.contains?(&1.message, "[:string, :string]"))
    assert layer_error.message =~ "unavailable on data layer `Ash.DataLayer.Mnesia`"
  end

  test "native expression function signature errors underline the authored calls" do
    source = """
    spark 1
    resource SparkDiagnostics.BuiltinSignatures do
      storage embedded
      attributes do
        attribute :title, :string
        attribute :views, :integer
      end
      calculations do
        calculate :valid, :integer, expr(string_length(title))
        calculate :bad_type, :integer, expr(string_length(views))
        calculate :bad_arity, :integer, expr(string_length(title, :bytes, :extra))
      end
    end
    """

    assert [wrong_type, wrong_arity] = Diagnostics.check([{"native_signatures.spark", source}])
    assert wrong_type.message =~ "views"
    assert wrong_type.message =~ ":integer"
    assert wrong_arity.message =~ "string_length/3"

    for diagnostic <- [wrong_type, wrong_arity] do
      line = Enum.at(String.split(source, "\n"), diagnostic.line - 1)

      assert binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column) ==
               "string_length"
    end
  end

  test "custom expressions validate typed references and nested expressions in Spark" do
    source = """
    spark 1
    resource SparkDiagnostics.CustomTypedArguments do
      storage embedded
      attributes do
        attribute :title, :string
        attribute :views, :integer
      end
      calculations do
        calculate :valid, :float, expr(jaro_distance(title, "Edition"))
        calculate :field_type, :float, expr(jaro_distance(views, "Edition"))
        calculate :nested_type, :float, expr(jaro_distance(string_length(title), "Edition"))
      end
    end
    """

    diagnostics = Diagnostics.check([{"custom_typed_arguments.spark", source}])

    assert Enum.map(diagnostics, &{&1.line, &1.severity}) == [{10, :error}, {11, :error}]

    for diagnostic <- diagnostics do
      assert diagnostic.message =~ "expects arguments matching [:string, :string]"
      line = Enum.at(String.split(source, "\n"), diagnostic.line - 1)

      assert binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column) ==
               "jaro_distance"
    end
  end

  test "native calculation argument errors and load warnings use the authored input ranges" do
    source = """
    spark 1
    resource SparkDiagnostics.CalculationArguments.Author do
      storage ets
      domain SparkDiagnostics.CalculationArguments
      attributes do uuid_primary_key :id end
      calculations do
        calculate :render, :string, expr(arg(:locale)) do
          argument :locale, :string, allow_nil?: false
          argument :limit, :integer
        end
      end
    end

    resource SparkDiagnostics.CalculationArguments.Post do
      storage ets
      domain SparkDiagnostics.CalculationArguments
      attributes do
        uuid_primary_key :id
        attribute :load, :string
      end
      relationships do belongs_to :author, SparkDiagnostics.CalculationArguments.Author end
      calculations do
        calculate :unknown, :string, expr(author.render([lcoale: "en"]))
        calculate :invalid, :string, expr(call(:author.render, locale: "en", limit: "unlimited"))
        calculate :missing, :string, expr(author.render([]))
        calculate :inline_load, :string, expr(load), load: [:load]
        calculate :block_load, :string, expr(load) do
          load [:load]
        end
      end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.CalculationArguments,
            SparkDiagnostics.CalculationArguments.Author,
            SparkDiagnostics.CalculationArguments.Post
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    lines = String.split(source, "\n")

    assert diagnostics =
             Diagnostics.check([{"calculation_inputs.spark", source}])
             |> Enum.sort_by(& &1.line)

    assert [
             %{message: unknown},
             %{message: invalid},
             %{message: missing},
             %{message: inline_warning},
             %{message: block_warning}
           ] = diagnostics

    assert unknown =~ "No such input `lcoale` for calculation render"
    assert invalid =~ "calculation argument limit in render: is invalid"
    assert missing =~ "calculation argument locale in render: is required"
    assert inline_warning =~ "The `load` option is used on expression calculation"
    assert block_warning =~ "The `load` option is used on expression calculation"

    assert Enum.map(diagnostics, fn diagnostic ->
             line = Enum.at(lines, diagnostic.line - 1)

             token =
               binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)

             {diagnostic.line, diagnostic.severity, token, diagnostic.column}
           end) == [
             {23, :error, "lcoale", 53},
             {24, :error, "limit", 73},
             {25, :error, "author.render", 38},
             {26, :warning, "load", 49},
             {28, :warning, "load", 6}
           ]
  end

  test "native sort errors locate calculation arguments and invalid fields" do
    source = """
    spark 1
    resource SparkDiagnostics.SortInputs.Child do
      domain SparkDiagnostics.SortInputs
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :score, :integer
      end
      actions do defaults [:read] end
      relationships do belongs_to :post, SparkDiagnostics.SortInputs.Post end
      calculations do
        calculate :rank, :integer, expr(score * arg(:weight)) do
          argument :weight, :integer, allow_nil?: false
        end
      end
    end
    resource SparkDiagnostics.SortInputs.Post do
      domain SparkDiagnostics.SortInputs
      storage ets
      attributes do uuid_primary_key :id end
      relationships do
        has_many :children, SparkDiagnostics.SortInputs.Child do
          sort [rank: {%{"wieght" => 2}, :desc}]
        end
      end
      aggregates do
        first :top, :children, :score do
          sort [rank: {[weight: "large"], :desc}]
        end
      end
      actions do
        read :invalid do
          prepare build(sort: [unlisted: :asc])
        end
        read :paginated do
          pagination do
            keyset? true
            stable_sort [id: :down]
          end
        end
      end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.SortInputs,
            SparkDiagnostics.SortInputs.Child,
            SparkDiagnostics.SortInputs.Post
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    diagnostics = Diagnostics.check([{"sort_inputs.spark", source}]) |> Enum.sort_by(& &1.line)
    assert Enum.all?(diagnostics, &(&1.severity == :error))

    assert Enum.map(diagnostics, fn diagnostic ->
             line = Enum.at(String.split(source, "\n"), diagnostic.line - 1)
             binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)
           end) == [~s("wieght"), "weight", "unlisted", ":down"]
  end

  defmodule LoadCallback do
    use Ash.Resource.Calculation

    def default_suffix do
      send(self(), :load_default_called)
      "!"
    end

    @impl true
    def calculate(records, _opts, _context), do: Enum.map(records, & &1.title)

    @impl true
    def load(_query, _opts, _context) do
      send(self(), :calculation_load_called)
      []
    end
  end

  test "native input diagnostics cover nested loads without running callbacks" do
    source = """
    spark 1
    resource SparkDiagnostics.LoadInputs.Child do
      domain SparkDiagnostics.LoadInputs
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      relationships do belongs_to :parent, SparkDiagnostics.LoadInputs.Parent end
      calculations do
        calculate :label, :string, expr(title) do
          argument :suffix, :string, allow_nil?: false
        end
        calculate :host_label, :string, #{inspect(LoadCallback)} do
          argument :suffix, :string, allow_nil?: false, default: implementation(suffix)
        end
      end
    end
    resource SparkDiagnostics.LoadInputs.Parent do
      domain SparkDiagnostics.LoadInputs
      storage ets
      attributes do uuid_primary_key :id end
      relationships do has_many :children, SparkDiagnostics.LoadInputs.Child end
      calculations do
        calculate :summary, :string, #{inspect(LoadCallback)} do
          load [children: [label: %{sufix: "!"}]]
        end
      end
      actions do
        defaults [create: []]
        read :list do
          prepare build(load: [children: [label: %{}, host_label: %{as: :named_host_label}, :typo]])
        end
        read :strict do
          prepare build(strict_load: [children: [label: {%{"extra" => 3}, []}]])
        end
      end
      pub_sub do
        module #{inspect(LoadCallback)}
        publish :create, "created", load: [children: [label: %{suffx: "!"}]]
      end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.LoadInputs,
            SparkDiagnostics.LoadInputs.Child,
            SparkDiagnostics.LoadInputs.Parent
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    diagnostics =
      Diagnostics.check([{"load_inputs.spark", source}],
        bindings: %{"suffix" => &LoadCallback.default_suffix/0}
      )
      |> Enum.sort_by(&{&1.line, &1.column})

    assert Enum.all?(diagnostics, &(&1.severity == :error))

    assert Enum.map(diagnostics, fn diagnostic ->
             line = Enum.at(String.split(source, "\n"), diagnostic.line - 1)
             binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)
           end) == ["sufix", "label", ":typo", ~s("extra"), "suffx"]

    refute_received :load_default_called
    refute_received :calculation_load_called
  end

  test "native relationship warnings point at each missing field, incompatible field, or hop" do
    source = """
    spark 1
    alias SparkDiagnostics.RelationPaths.Point, as: Point

    resource SparkDiagnostics.RelationPaths.Point do
      domain SparkDiagnostics.RelationPaths
      storage ets
      attributes do uuid_primary_key :id end
    end

    resource SparkDiagnostics.RelationPaths.Link do
      domain SparkDiagnostics.RelationPaths
      storage ets
      attributes do uuid_primary_key :id end
      actions do defaults [:read, :create] end
      relationships do
        belongs_to :point, Point
        belongs_to :owner, SparkDiagnostics.RelationPaths.Owner
      end
    end

    resource SparkDiagnostics.RelationPaths.Owner do
      domain SparkDiagnostics.RelationPaths
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :external_id, :integer
      end
      relationships do
        has_many :links, SparkDiagnostics.RelationPaths.Link
        has_many :bad_hop, Point, through: [:links, :ponit]
        has_one :bad_block_hop, Point do
          through [:links, :typo]
        end
        has_many :wrong_target, Point, through: [:links]
        has_many :missing_read, SparkDiagnostics.RelationPaths.Link, read_action: :missing
        has_many :wrong_type, SparkDiagnostics.RelationPaths.Link do
          read_action :create
        end
        has_many :invalid, SparkDiagnostics.RelationPaths.Link, destination_attribute: :owenr_id
        has_one :incompatible, Point, source_attribute: :external_id, destination_attribute: :id
        many_to_many :invalid_join, Point do
          through SparkDiagnostics.RelationPaths.Link
          source_attribute_on_join_resource :owner_iid
          destination_attribute_on_join_resource :point_iid
        end
      end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.RelationPaths,
            SparkDiagnostics.RelationPaths.Point,
            SparkDiagnostics.RelationPaths.Link,
            SparkDiagnostics.RelationPaths.Owner
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    diagnostics =
      Diagnostics.check([{"relationship_paths.spark", source}]) |> Enum.sort_by(& &1.line)

    assert Enum.all?(diagnostics, &(&1.severity == :warning))

    assert Enum.map(diagnostics, fn item ->
             line = Enum.at(String.split(source, "\n"), item.line - 1)
             binary_part(line, item.column, item.end_column - item.column)
           end) == [
             ":ponit",
             ":typo",
             "Point",
             ":missing",
             ":create",
             ":owenr_id",
             ":external_id",
             ":owner_iid",
             ":point_iid"
           ]
  end

  test "circular through warnings underline the hop leading to the cycle" do
    source = """
    spark 1
    resource SparkDiagnostics.ThroughCycle.Left do
      domain SparkDiagnostics.ThroughCycle
      storage ets
      attributes do uuid_primary_key :id end
      relationships do
        has_one :next, __MODULE__, no_attributes?: true
        has_one :exposed, __MODULE__, through: [:next]
        has_one :repeated, __MODULE__, through: [:exposed, :exposed]
        has_many :right, SparkDiagnostics.ThroughCycle.Right, no_attributes?: true
        has_many :recursive, __MODULE__, through: [:recursive]
        has_many :across, SparkDiagnostics.ThroughCycle.Right do
          through [:right, :back]
        end
      end
    end
    resource SparkDiagnostics.ThroughCycle.Right do
      domain SparkDiagnostics.ThroughCycle
      storage ets
      attributes do uuid_primary_key :id end
      relationships do
        has_many :left, SparkDiagnostics.ThroughCycle.Left, no_attributes?: true
        has_many :back, __MODULE__, through: [:left, :across]
      end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.ThroughCycle,
            SparkDiagnostics.ThroughCycle.Left,
            SparkDiagnostics.ThroughCycle.Right
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    diagnostics =
      Diagnostics.check([{"circular_through.spark", source}])
      |> Enum.sort_by(& &1.line)

    assert Enum.map(diagnostics, fn item ->
             assert item.severity == :warning
             assert item.message =~ "Circular through relationship path"
             line = Enum.at(String.split(source, "\n"), item.line - 1)
             binary_part(line, item.column, item.end_column - item.column)
           end) == [":recursive", ":back", ":across"]
  end

  test "relationship read arguments warn on the authored key using the native action schema" do
    source = """
    spark 1
    resource SparkDiagnostics.ReadInputs.Comment do
      domain SparkDiagnostics.ReadInputs
      storage ets
      attributes do uuid_primary_key :id end
      relationships do belongs_to :post, SparkDiagnostics.ReadInputs.Post end
      actions do
        read :all do
          primary? true
        end
        read :filtered do
          argument :minimum, :integer, allow_nil?: false
          argument :internal, :integer, public?: false
          argument :scores, {:array, :integer}, constraints: [items: [min: 1]]
          argument :host_count, Ash.SparkFile.DiagnosticsTest.HostConstrainedInteger
          skip_unknown_inputs [:legacy]
        end
        read :permissive do
          skip_unknown_inputs [:*]
          argument :threshold, :integer, constraints: [min: 1]
        end
      end
    end

    resource SparkDiagnostics.ReadInputs.Post do
      domain SparkDiagnostics.ReadInputs
      storage ets
      @input %{misspelled: 1}
      @invalid_count "many"
      attributes do uuid_primary_key :id end
      relationships do
        has_many :comments, SparkDiagnostics.ReadInputs.Comment,
          read_action: :filtered,
          read_action_arguments: %{minimum: "2", legacy: 2, minimun: 4, host_count: "host-only"}

        has_many :filtered, SparkDiagnostics.ReadInputs.Comment do
          read_action :filtered
          read_action_arguments %{"absent": 1, :internal => 2}
        end

        has_many :all, SparkDiagnostics.ReadInputs.Comment, read_action_arguments: @input
        has_many :permissive, SparkDiagnostics.ReadInputs.Comment,
          read_action: :permissive, read_action_arguments: %{ignored: true, threshold: 0}

        has_many :invalid_value, SparkDiagnostics.ReadInputs.Comment do
          read_action :filtered
          read_action_arguments %{:minimum => @invalid_count, scores: [1, 0]}
        end

        has_many :null_value, SparkDiagnostics.ReadInputs.Comment,
          read_action: :filtered, read_action_arguments: %{minimum: nil}

        has_many :delegated, SparkDiagnostics.ReadInputs.Comment,
          through: [:comments], read_action_arguments: %{unused: true}

        has_many :invalid, SparkDiagnostics.ReadInputs.Comment,
          read_action: :typo, read_action_arguments: %{unreachable: true}
      end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.ReadInputs,
            SparkDiagnostics.ReadInputs.Comment,
            SparkDiagnostics.ReadInputs.Post
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    diagnostics =
      Diagnostics.check([{"relationship_read_inputs.spark", source}])
      |> Enum.sort_by(&{&1.line, &1.column})

    assert Enum.all?(diagnostics, &(&1.severity == :warning))

    {value_diagnostics, diagnostics} =
      Enum.split_with(diagnostics, &String.starts_with?(&1.message, "Invalid value for argument"))

    assert Enum.map(value_diagnostics, fn item ->
             line = source |> String.split("\n") |> Enum.at(item.line - 1)
             binary_part(line, item.column, item.end_column - item.column)
           end) == ["0", "@invalid_count", "[1, 0]", "nil"]

    assert Enum.map(value_diagnostics, & &1.message) |> Enum.at(3) =~
             "argument minimum is required"

    assert Enum.map(diagnostics, fn item ->
             line = source |> String.split("\n") |> Enum.at(item.line - 1)
             {binary_part(line, item.column, item.end_column - item.column), item.message}
           end) == [
             {"minimun",
              "Unknown argument :minimun for read action :filtered on SparkDiagnostics.ReadInputs.Comment."},
             {~s("absent"),
              "Unknown argument :absent for read action :filtered on SparkDiagnostics.ReadInputs.Comment."},
             {":internal",
              "Unknown argument :internal for read action :filtered on SparkDiagnostics.ReadInputs.Comment."},
             {"@input",
              "Unknown argument :misspelled for read action :all on SparkDiagnostics.ReadInputs.Comment."},
             {"unused",
              "Unknown argument :unused for read action :filtered on SparkDiagnostics.ReadInputs.Comment."},
             {":typo",
              "Relationship :invalid has no read action :typo on SparkDiagnostics.ReadInputs.Comment."}
           ]
  end

  test "native relationship read map errors underline the rejected key or constant" do
    source = """
    spark 1
    resource SparkDiagnostics.ReadInputKeys.Comment do
      domain SparkDiagnostics.ReadInputKeys
      storage ets
      attributes do uuid_primary_key :id end
      relationships do belongs_to :post, SparkDiagnostics.ReadInputKeys.Post end
      actions do defaults [:read] end
    end

    resource SparkDiagnostics.ReadInputKeys.Post do
      domain SparkDiagnostics.ReadInputKeys
      storage ets
      @keys %{"constant key" => 1}
      attributes do uuid_primary_key :id end
      relationships do
        $relationship
      end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.ReadInputKeys,
            SparkDiagnostics.ReadInputKeys.Comment,
            SparkDiagnostics.ReadInputKeys.Post
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    relationship = "has_many :comments, SparkDiagnostics.ReadInputKeys.Comment"

    for {options, token} <- [
          {~s(, read_action_arguments: %{"invalid key" => 1}), ~s("invalid key")},
          {" do\n      read_action_arguments %{-0x10 => 1}\n    end", "-0x10"},
          {", read_action_arguments: @keys", "@keys"}
        ] do
      input = String.replace(source, "$relationship", relationship <> options)

      assert [%{severity: :error, message: message} = error] =
               Diagnostics.check([{"relationship_read_keys.spark", input}])

      assert message =~ "invalid value for map key: expected atom"
      line = input |> String.split("\n") |> Enum.at(error.line - 1)
      assert binary_part(line, error.column, error.end_column - error.column) == token
    end
  end

  test "a missing relationship source rejected by Ecto points to the source field" do
    source = """
    spark 1
    resource SparkDiagnostics.RelationSource.Post do
      storage ets
      domain SparkDiagnostics.RelationSource
      attributes do uuid_primary_key :id end
      relationships do
        has_one :related, SparkDiagnostics.RelationSource.Post do
          source_attribute :id_typo
        end
      end
    end
    """

    diagnostics = Diagnostics.check([{"relationship_source.spark", source}])

    assert [%{line: 8, severity: :error, message: message, column: column, end_column: last}] =
             diagnostics

    assert message =~ "schema does not have the field :id_typo"
    line = Enum.at(String.split(source, "\n"), 7)
    assert binary_part(line, column, last - column) == ":id_typo"
  end

  test "read filters and fragment calculations report unknown functions in their own source" do
    resource = """
    spark 1
    resource SparkDiagnostics.SharedExpression do
      storage embedded
      use_options fragments: [SparkDiagnostics.SharedFilters]
      attributes do attribute :title, :string end
      actions do
        read :main do
          filter expr(unknown_local(title))
          filter expr(unknown_second(title))
        end
      end
    end
    """

    fragment = """
    spark 1
    fragment SparkDiagnostics.SharedFilters for resource do
      actions do
        read :search do
          filter expr(unknown_shared(title))
        end
      end
      calculations do
        calculate :broken, :string, expr(unknown_format(title))
      end
    end
    """

    on_exit(fn ->
      for module <- [SparkDiagnostics.SharedExpression, SparkDiagnostics.SharedFilters] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    sources = %{"resource.spark" => resource, "fragment.spark" => fragment}

    diagnostics = Diagnostics.check(Enum.to_list(sources))

    assert Enum.sort(Enum.map(diagnostics, &{&1.file, &1.line})) == [
             {"fragment.spark", 5},
             {"fragment.spark", 9},
             {"resource.spark", 8},
             {"resource.spark", 9}
           ]

    for diagnostic <- diagnostics do
      line = sources[diagnostic.file] |> String.split("\n") |> Enum.at(diagnostic.line - 1)
      call = binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)

      assert diagnostic.severity == :error
      assert call =~ ~r/^unknown_\w+$/
      assert diagnostic.message =~ "No such function #{call}"
    end
  end

  test "expression diagnostics identify missing fields and the failing relationship segment" do
    source = """
    spark 1
    resource SparkDiagnostics.ExpressionFields.Post do
      domain SparkDiagnostics.ExpressionFields
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      actions do
        defaults [:read]
        read :bad_local do
          filter expr("🧭" != "" and title == missing_title)
        end
        read :bad_dotted do
          filter expr(comments.
            missing_text == "body")
        end
        read :bad_path do
          filter expr(comments.missing_author.name == "Ada")
        end
        read :bad_exists do
          filter expr(exists(comments, missing_comment_text == "body"))
        end
        read :bad_exists_path do
          filter expr(exists(comments.missing_author, name == "Ada"))
        end
        create :save do
          upsert? true
          upsert_condition expr(title != upsert_conflict(:missing_incoming_title))
        end
        update :rename do
          change atomic_update(:title, expr(^atomic_ref(:missing_atomic_title)))
        end
      end
      relationships do
        has_many :comments, SparkDiagnostics.ExpressionFields.Comment
        has_many :filtered_comments, SparkDiagnostics.ExpressionFields.Comment do
          filter expr(text == parent(missing_parent_title))
        end
      end
      calculations do
        calculate :broken, :string, expr(ref(:missing_calculation_field))
      end
    end
    resource SparkDiagnostics.ExpressionFields.Comment do
      domain SparkDiagnostics.ExpressionFields
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :post_id, :uuid
        attribute :text, :string
      end
      actions do defaults [:read] end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.ExpressionFields,
            SparkDiagnostics.ExpressionFields.Post,
            SparkDiagnostics.ExpressionFields.Comment
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    lines = String.split(source, "\n")
    diagnostics = Diagnostics.check([{"missing_fields.spark", source}])

    assert length(diagnostics) == 9

    for {diagnostic, {name, type, target}} <-
          Enum.zip(Enum.sort_by(diagnostics, & &1.line), [
            {"missing_title", "field", "Post"},
            {"missing_text", "field", "Comment"},
            {"missing_author", "relationship", "Comment"},
            {"missing_comment_text", "field", "Comment"},
            {"missing_author", "relationship", "Comment"},
            {"missing_incoming_title", "field", "Post"},
            {"missing_atomic_title", "field", "Post"},
            {"missing_parent_title", "field", "Post"},
            {"missing_calculation_field", "field", "Post"}
          ]) do
      line = Enum.at(lines, diagnostic.line - 1)
      {offset, _} = :binary.match(line, name)
      column = line |> binary_part(0, offset) |> Ash.SparkFile.Parser.utf16_length()
      end_column = column + String.length(name)

      assert %{
               file: "missing_fields.spark",
               severity: :error,
               column: ^column,
               end_column: ^end_column
             } = diagnostic

      assert diagnostic.message =~
               "No such #{type} #{name} for resource SparkDiagnostics.ExpressionFields.#{target}"
    end
  end

  test "relationship filter diagnostics resolve destination fields and parent references" do
    source = """
    spark 1
    resource SparkDiagnostics.FilterScope.Post do
      domain SparkDiagnostics.FilterScope
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      relationships do
        has_many :comments, SparkDiagnostics.FilterScope.Comment do
          filter expr(comment_text == parent(title))
          filter expr(unknown_relation(comment_text))
        end
      end
    end
    resource SparkDiagnostics.FilterScope.Comment do
      domain SparkDiagnostics.FilterScope
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :post_id, :uuid
        attribute :comment_text, :string
      end
      actions do defaults [:read] end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.FilterScope,
            SparkDiagnostics.FilterScope.Post,
            SparkDiagnostics.FilterScope.Comment
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    line = source |> String.split("\n") |> Enum.at(11)
    {column, length} = :binary.match(line, "unknown_relation")
    end_column = column + length

    assert [
             %{
               file: "related_filter.spark",
               line: 12,
               column: ^column,
               end_column: ^end_column,
               severity: :error,
               message: message
             }
           ] = Diagnostics.check([{"related_filter.spark", source}])

    assert message =~
             "No such function unknown_relation for resource SparkDiagnostics.FilterScope.Comment"
  end

  test "missing code interface targets point back to the domain fragment options" do
    source = File.read!(Path.join([__DIR__, "fixtures", "domain_interfaces.spark"]))

    for {option, original, replacement, base} <- [
          {"action", "create", "missing_write", SparkDiagnostics.InterfaceAction},
          {"calculation", "headline", "missing_headline", SparkDiagnostics.InterfaceCalculation}
        ] do
      broken =
        source
        |> String.replace("SparkExamples.Interface", inspect(base))
        |> String.replace("#{option} :#{original}", "#{option} :#{replacement}")

      on_exit(fn ->
        for suffix <- [Post, Draft, Blog, BlogInterfaces, Posts, Formatting, Post.Local] do
          module = Module.concat(base, suffix)
          :code.purge(module)
          :code.delete(module)
        end

        :code.purge(base)
        :code.delete(base)
      end)

      diagnostics = Diagnostics.check([{"interfaces.spark", broken}])

      assert [%{line: line, column: column, end_column: end_column, message: message}] =
               Enum.filter(diagnostics, &(&1.severity == :error))

      source_line = broken |> String.split("\n") |> Enum.at(line - 1)
      assert String.trim(source_line) == "#{option} :#{replacement}"
      assert binary_part(source_line, column, end_column - column) == ":#{replacement}"
      assert message =~ "refers to a non-existent #{option} #{replacement}"
    end
  end

  test "action input diagnostics point to explicit, inherited, and generated accept entries" do
    template = """
    spark 1
    resource SparkDiagnostics.ActionInputs.Post do
      domain SparkDiagnostics.ActionInputs
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string, public?: true
        attribute :locked, :string, writable?: false
      end
      actions do
        ACTIONS
      end
    end
    """

    for {actions, expected, severity} <- [
          {"create :save, accept: [:title, :typo]", ":typo", :error},
          {"default_accept [:typo]\n    create :save", ":typo", :error},
          {"defaults [read, create: [:typo]]", ":typo", :error},
          {"create :save do accept [:locked] end", ":locked", :warning},
          {"default_accept [:locked]\n    defaults [:create, :update]", ":locked", :warning},
          {"defaults [create: [:locked], update: [:locked]]", ":locked", :warning},
          {"create :save, accept: [:title], require_attributes: [:typo]", ":typo", :error},
          {"create :save, accept: [:title], allow_nil_input: [:typo]", ":typo", :warning}
        ] do
      source = String.replace(template, "ACTIONS", actions)
      diagnostics = Diagnostics.check([{"action_inputs.spark", source}])

      assert diagnostics != [], actions

      for %{line: line, column: first, end_column: last} = diagnostic <- diagnostics do
        assert diagnostic.severity == severity, actions
        text = Enum.at(String.split(source, "\n"), line - 1)
        assert binary_part(text, first, last - first) == expected, actions
      end

      if actions =~ "create: [:locked], update:" do
        assert diagnostics |> Enum.map(& &1.column) |> Enum.uniq() |> length() == 2
      end
    end
  end

  test "map return warnings point to the invalid target or the map missing a return" do
    template = """
    spark 1
    reactor SparkDiagnostics.MapReturn.Workflow do
      input :items
      collect :outer do argument :items, input(items) end
      map :each do
        source input(items)
        collect :first do argument :value, element(each) end
        collect :second do argument :value, result(first) end
        RETURN
      end
      return each
    end
    """

    for {declared_return, expected, reason} <- [
          {"return :outer", ":outer", "does not refer to a direct descendant"},
          {"return nil", ":each", "must specify which step to use as the return value"},
          {"", ":each", "must specify which step to use as the return value"}
        ] do
      source = String.replace(template, "RETURN", declared_return)

      assert [
               %{
                 line: line,
                 column: first,
                 end_column: last,
                 severity: :warning,
                 message: message
               }
             ] =
               Diagnostics.check([{"map_return.spark", source}])
               |> Enum.reject(&String.contains?(&1.message, "@_spark_dsl_opts"))

      text = Enum.at(String.split(source, "\n"), line - 1)
      assert binary_part(text, first, last - first) == expected
      assert message =~ reason
      refute message =~ "CaseClauseError"
    end
  end

  test "group and around bodies report references outside their declared scope" do
    for {declaration, options} <- [
          {"group :nested",
           "before_all implementation(before_group)\n    after_all implementation(after_group)"},
          {"around :nested, implementation(around_group)", ""}
        ] do
      source = """
      spark 1
      reactor SparkDiagnostics.Isolated.Workflow do
        input :title
        collect :outer do argument :title, input(title) end
        #{declaration} do
          #{options}
          argument :local, input(title)
          collect :first do argument :value, input(local) end
          collect :second do
            argument :local, result(first)
            argument :title, input(:title)
            argument :outer, result(:outer)
          end
        end
        return nested
      end
      """

      bindings = %{
        "before_group" => &__MODULE__.before_group/3,
        "after_group" => &__MODULE__.after_group/1,
        "around_group" => &__MODULE__.around_group/4
      }

      diagnostics = Diagnostics.check([{"isolated.spark", source}], bindings: bindings)

      assert Enum.sort_by(diagnostics, & &1.line)
             |> Enum.map(fn diagnostic ->
               assert diagnostic.severity == :warning
               text = Enum.at(String.split(source, "\n"), diagnostic.line - 1)
               binary_part(text, diagnostic.column, diagnostic.end_column - diagnostic.column)
             end) == [":title", ":outer"]
    end
  end

  def before_group(arguments, context, steps), do: {:ok, arguments, context, steps}
  def after_group(result), do: {:ok, result}
  def around_group(arguments, context, steps, run), do: run.(arguments, context, steps)

  test "switch return warnings are local to each branch and permit enclosing results" do
    source = """
    spark 1
    reactor SparkDiagnostics.SwitchReturn.Workflow do
      input :title
      collect :outer do argument :title, input(title) end
      switch :choose do
        on input(title)
        matches? {String, :valid?, []} do
          collect :matched do argument :title, input(title) end
          return :outer
        end
        default do
          collect :fallback do argument :title, input(title) end
          return :matched
        end
      end
      return choose
    end
    """

    assert [%{line: line, column: first, end_column: last, severity: :warning, message: message}] =
             Diagnostics.check([{"switch_return.spark", source}])
             |> Enum.reject(&String.contains?(&1.message, "@_spark_dsl_opts"))

    text = Enum.at(String.split(source, "\n"), line - 1)
    assert binary_part(text, first, last - first) == ":matched"
    assert message =~ "not declared in this Reactor scope"
  end

  test "nested Reactor references use the map and switch branch scopes" do
    source = """
    spark 1
    reactor SparkDiagnostics.NestedFlowRefs.Workflow do
      input :title
      input :items
      collect :root do argument :title, input(title) end
      map :each do
        source input(items)
        collect :prepared do argument :value, element(each) end
        collect :output do
          argument :missing_result, result(:prepard)
          argument :missing_map, element(:other_map)
          argument :local, result(prepared)
          argument :outer, result(root)
        end
        return output
      end
      switch :choose do
        on input(title)
        matches? implementation(always) do
          collect :only_match do argument :title, input(title) end
          collect :branch_result do argument :title, result(only_match) end
          return branch_result
        end
        default do
          collect :branch_result do
            argument :missing_input, input(:titel)
            argument :wrong_branch, result(:only_match)
          end
          return branch_result
        end
      end
      return choose
    end
    """

    diagnostics =
      Diagnostics.check([{"nested_flow_refs.spark", source}],
        bindings: %{"always" => &__MODULE__.always/1}
      )
      |> Enum.filter(&String.starts_with?(&1.message, "Step "))
      |> Enum.sort_by(&{&1.line, &1.column})

    assert Enum.map(diagnostics, fn diagnostic ->
             %{line: line, column: first, end_column: last, severity: severity} = diagnostic
             text = Enum.at(String.split(source, "\n"), line - 1)
             {binary_part(text, first, last - first), severity}
           end) == [
             {":prepard", :warning},
             {":other_map", :warning},
             {":titel", :error},
             {":only_match", :warning}
           ]
  end

  def always(_), do: true

  test "Reactor errors underline unknown input, result, and return references" do
    source = """
    spark 1
    reactor SparkDiagnostics.FlowReferences.Workflow do
      input :title
      collect :payload do argument :title, input(title) end
      collect :formatted do argument :title, result(payload) end
      return formatted
    end
    """

    for {original, replacement, token, expected} <- [
          {"result(payload)", "result(:paylod)", ":paylod", "which cannot be found"},
          {"return formatted", "return :formated", ":formated", "does not correspond"},
          {"input(title)", "input(:titel)", ":titel", "references unknown Reactor input"}
        ] do
      broken = String.replace(source, original, replacement)

      assert [%{line: line, column: first, end_column: last, severity: :error, message: message}] =
               Diagnostics.check([{"flow_references.spark", broken}])
               |> Enum.filter(&(&1.severity == :error))

      text = Enum.at(String.split(broken, "\n"), line - 1)
      assert binary_part(text, first, last - first) == token
      assert message =~ expected
      refute message =~ "## Graph"
    end
  end

  test "Reactor diagnostics point to invalid references in attached fragments" do
    host = """
    spark 1
    reactor SparkDiagnostics.ReactorFragments.Flow do
      use_options fragments: [SparkDiagnostics.ReactorFragments.Steps]
      input :title
      return :payload
    end
    """

    fragment = """
    spark 1
    fragment SparkDiagnostics.ReactorFragments.Steps for reactor do
      collect :payload do argument :title, REFERENCE end
    end
    """

    for {reference, token, expected} <- [
          {"input(:titel)", ":titel", "references unknown Reactor input"},
          {"result(:missing)", ":missing", "which cannot be found"}
        ] do
      source = String.replace(fragment, "REFERENCE", reference)

      assert [
               %{
                 file: "steps.spark",
                 line: line,
                 column: first,
                 end_column: last,
                 message: message
               }
             ] =
               Diagnostics.check([{"flow.spark", host}, {"steps.spark", source}])
               |> Enum.filter(&(&1.severity == :error))

      assert binary_part(Enum.at(String.split(source, "\n"), line - 1), first, last - first) ==
               token

      assert message =~ expected
    end
  end

  test "Reactor cycle errors underline the dependencies that form each cycle" do
    root = """
    spark 1
    reactor SparkDiagnostics.Cycle.Workflow do
      collect :first do argument :value, result(:second) end
      step :second, Reactor.Step.ReturnAllArguments do
        argument :value, value("Spark")
        wait_for :first
      end
      collect :downstream do argument :value, result(:second) end
      collect :third do argument :value, result(:fourth) end
      collect :fourth do argument :value, result(:third) end
      return downstream
    end
    """

    transaction = """
    spark 1
    resource SparkDiagnostics.TransactionCycle.Post do
      domain SparkDiagnostics.TransactionCycle
      storage mnesia
      attributes do uuid_primary_key :id end
    end
    reactor SparkDiagnostics.TransactionCycle.Workflow do
      transaction :save, SparkDiagnostics.TransactionCycle.Post do
        collect :first do argument :value, result(:second) end
        collect :second do argument :value, result(:first) end
        return second
      end
      return save
    end
    """

    map = """
    spark 1
    reactor SparkDiagnostics.MapCycle.Workflow do
      collect :outer do argument :value, result(:each) end
      map :each do
        source value(["Spark"])
        collect :mapped do argument :value, result(:outer) end
        return mapped
      end
      return each
    end
    """

    for {source, expected} <- [
          {root, [{3, ":second"}, {6, ":first"}, {9, ":fourth"}, {10, ":third"}]},
          {transaction, [{9, ":second"}, {10, ":first"}]},
          {map, [{3, ":each"}, {6, ":outer"}]}
        ] do
      diagnostics = Diagnostics.check([{"cycle.spark", source}])

      assert Enum.map(diagnostics, fn diagnostic ->
               assert diagnostic.file == "cycle.spark"
               assert diagnostic.severity == :error
               assert diagnostic.message == "Reactor contains cyclic dependencies."
               %{line: line, column: first, end_column: last} = diagnostic
               text = Enum.at(String.split(source, "\n"), line - 1)
               {line, binary_part(text, first, last - first)}
             end) == expected
    end
  end

  test "missing wait_for dependencies underline the individual step name" do
    source = """
    spark 1
    reactor SparkDiagnostics.Dependencies.Workflow do
      collect :outer do argument :title, value("Spark") end
      step :next, Reactor.Step.ReturnAllArguments do
        wait_for DEPENDENCIES
      end
      return next
    end
    """

    for dependencies <- [":outre", "[:outer, :outre]", "[\n      :outer,\n      :outre\n    ]"] do
      broken = String.replace(source, "DEPENDENCIES", dependencies)

      assert [%{line: line, column: first, end_column: last, severity: :error, message: message}] =
               Diagnostics.check([{"wait_for.spark", broken}])

      text = Enum.at(String.split(broken, "\n"), line - 1)
      assert binary_part(text, first, last - first) == ":outre"
      assert message =~ "which cannot be found"
    end
  end

  test "transaction errors underline unknown templates and return targets" do
    template = """
    spark 1
    resource SparkDiagnostics.Transaction.Post do
      domain SparkDiagnostics.Transaction
      storage mnesia
      attributes do uuid_primary_key :id end
    end
    reactor SparkDiagnostics.Transaction.Workflow do
      input :title
      collect :outer do argument :title, input(title) end
      transaction :save, SparkDiagnostics.Transaction.Post do
        collect :payload do
          argument :direct, input(INPUT)
          argument :from_outer, result(RESULT)
        end
        RETURN
      end
      return save
    end
    """

    for {input, result, return, expected, reason} <- [
          {":titel", ":outer", "return :payload", ":titel", "unknown Reactor input"},
          {":title", ":outre", "return :payload", ":outre", "which cannot be found"},
          {":title", ":outer", "return :paylod", ":paylod", "has no step named"}
        ] do
      source =
        template
        |> String.replace("INPUT", input)
        |> String.replace("RESULT", result)
        |> String.replace("RETURN", return)

      assert [%{severity: :error, line: line, column: first, end_column: last, message: message}] =
               Diagnostics.check([{"transaction.spark", source}])

      text = Enum.at(String.split(source, "\n"), line - 1)
      assert binary_part(text, first, last - first) == expected
      assert message =~ reason
    end
  end

  test "Reactor errors map generated Ash action inputs to the source action step" do
    source = """
    spark 1
    resource SparkDiagnostics.TransactionAction.Post do
      domain SparkDiagnostics.TransactionAction
      storage mnesia
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      actions do defaults [read, create: [:title]] end
    end
    reactor SparkDiagnostics.TransactionAction.Workflow do
      input :title
      ash do default_domain SparkDiagnostics.TransactionAction end
      transaction :save, SparkDiagnostics.TransactionAction.Post do
        create :post, SparkDiagnostics.TransactionAction.Post, :create do
          inputs %{title: input(:titel)}
        end
        return post
      end
      return save
    end
    """

    assert [%{severity: :error, line: line, column: first, end_column: last, message: message}] =
             Diagnostics.check([{"transaction_action.spark", source}])

    text = Enum.at(String.split(source, "\n"), line - 1)
    assert binary_part(text, first, last - first) == ":titel"
    assert message == "Step :post references unknown Reactor input :titel."
  end

  test "native Reactor composition errors underline extra arguments and the step missing inputs" do
    template = """
    spark 1
    reactor SparkDiagnostics.ComposeArgs.Child do
      input :title
      collect :result do argument :title, input(title) end
      return result
    end

    reactor SparkDiagnostics.ComposeArgs.Parent do
      input :title
      STEP :child, SparkDiagnostics.ComposeArgs.Child do
        ARGS
      end
      return child
    end
    """

    for {step, arguments, token, expected} <- [
          {"compose", "argument :title, input(title)\n    argument :typo, input(title)", ":typo",
           "extra arguments"},
          {"compose", "", ":child", "missing arguments"},
          {"recurse", "max_iterations 1\n    argument :typo, input(title)", ":child",
           "missing arguments"}
        ] do
      source = template |> String.replace("STEP", step) |> String.replace("ARGS", arguments)

      assert [%{line: line, column: first, end_column: last, severity: :error, message: message}] =
               Diagnostics.check([{"compose_args.spark", source}])
               |> Enum.filter(&(&1.severity == :error))

      text = Enum.at(String.split(source, "\n"), line - 1)
      assert binary_part(text, first, last - first) == token
      assert message =~ expected
      refute message =~ "## Arguments"
    end
  end

  test "missing inputs point to the first unbuilt sibling calling the same Reactor" do
    template = """
    spark 1
    reactor SparkDiagnostics.RepeatInputs.Child do
      input :title
      collect :result do argument :title, input(title) end
      return result
    end

    reactor SparkDiagnostics.RepeatInputs.Parent do
      input :title
      STEPS
    end
    """

    steps = """
    compose :first_valid, SparkDiagnostics.RepeatInputs.Child do
      argument :title, input(title)
    end
    compose :first_missing, SparkDiagnostics.RepeatInputs.Child
    compose :second_missing, SparkDiagnostics.RepeatInputs.Child
    return second_missing
    """

    inside_map = """
    map :each do
      source input(title)
      #{String.replace(String.trim_trailing(steps), "\n", "\n  ")}
    end
    return each
    """

    for declarations <- [steps, inside_map],
        repaired <- [false, true] do
      declarations =
        if repaired do
          String.replace(
            declarations,
            "compose :first_missing, SparkDiagnostics.RepeatInputs.Child",
            "compose :first_missing, SparkDiagnostics.RepeatInputs.Child do argument :title, input(title) end"
          )
        else
          declarations
        end

      source = String.replace(template, "STEPS", declarations)

      assert [%{line: line, column: first, end_column: last, message: message}] =
               Diagnostics.check([{"repeat_inputs.spark", source}])
               |> Enum.filter(&(&1.severity == :error))

      text = Enum.at(String.split(source, "\n"), line - 1)

      assert binary_part(text, first, last - first) ==
               if(repaired, do: ":second_missing", else: ":first_missing")

      assert message =~ "missing arguments"
    end
  end

  test "native Reactor recursion warnings point to the unbounded step" do
    source = """
    spark 1
    reactor SparkDiagnostics.RecursionBounds.Child do
      input :title
      collect :result do argument :title, input(title) end
      return result
    end

    reactor SparkDiagnostics.RecursionBounds.Parent do
      input :title
      recurse :unbounded, SparkDiagnostics.RecursionBounds.Child do
        argument :title, input(title)
      end
      return unbounded
    end
    """

    assert [%{line: line, column: first, end_column: last, severity: :warning, message: message}] =
             Diagnostics.check([{"recursion_bounds.spark", source}])
             |> Enum.filter(&String.contains?(&1.message, "Missing constraints for recursion"))

    text = Enum.at(String.split(source, "\n"), line - 1)
    assert binary_part(text, first, last - first) == ":unbounded"
    assert message =~ "max_iterations"
    assert message =~ "exit_condition"
  end

  test "native Reactor diagnostics point to every invalid action target" do
    source = """
    spark 1
    reactor SparkDiagnostics.ReactorTargets.Workflow do
      input :headline
      collect :result do argument :headline, input(headline) end
      return result
    end

    resource SparkDiagnostics.ReactorTargets.Publisher do
      domain SparkDiagnostics.ReactorTargets
      actions do
        action :wrong_target, :map do
          run reactor(String)
        end
        action :missing_input, :map do
          run SparkDiagnostics.ReactorTargets.Workflow
        end
      end
    end
    """

    warnings =
      Diagnostics.check([{"reactor_targets.spark", source}])
      |> Enum.filter(&String.contains?(&1.message, "actions -> action ->"))
      |> Enum.sort_by(& &1.line)

    assert Enum.map(warnings, fn diagnostic ->
             %{line: line, column: first, end_column: last, severity: :warning} = diagnostic
             text = Enum.at(String.split(source, "\n"), line - 1)
             binary_part(text, first, last - first)
           end) == ["String", "SparkDiagnostics.ReactorTargets.Workflow"]

    assert Enum.at(warnings, 0).message =~ "expects a Reactor module"
    assert Enum.at(warnings, 1).message =~ "Missing `:headline`"
  end

  test "temporal period errors point to native types, nested constraints, and action inputs" do
    template = """
    spark 1
    resource SparkDiagnostics.PeriodAttribute.Event do
      domain SparkDiagnostics.PeriodAttribute
      storage STORAGE
      temporal do
        strategy :context
        attribute :valid_at
      end
      attributes do
        uuid_primary_key :id
        ATTRIBUTE
      end
      actions do
        ACTIONS
      end
    end
    """

    period = """
    attribute :valid_at, :range do
      allow_nil? false
      constraints [
        inner_type: :utc_datetime_usec,
        lower: [inclusive?: true],
        upper: [inclusive?: false]
      ]
    end
    """

    for {storage, declaration, actions, expected, reason, severity} <- [
          {"ets", "attribute :valid_at, :string", "defaults [:read]", ":string",
           "to be an `Ash.Type.Range`", :error},
          {"ets", String.replace(period, ":utc_datetime_usec", ":date"), "defaults [:read]",
           "inner_type", "range over datetimes", :error},
          {"ets",
           String.replace(period, "upper: [inclusive?: false]", "upper: [inclusive?: true]"),
           "defaults [:read]", "inclusive?", "Got lower inclusive? true, upper true", :error},
          {"ets", String.replace(period, "allow_nil? false", "allow_nil? true"),
           "defaults [:read]", "true", "not to be `allow_nil? true`", :error},
          {"ets",
           String.replace(
             period,
             "upper: [inclusive?: false]",
             "upper: [inclusive?: false], resolution: duration(minute: 5)"
           ), "defaults [:read]", "resolution", "not to declare a `resolution:`", :error},
          {"ets",
           String.replace(
             period,
             "upper: [inclusive?: false]",
             "upper: [inclusive?: false, limit: ~U[2026-01-01 00:00:00Z]]"
           ), "defaults [:read]", "limit", "not to declare a `limit:`", :error},
          {"ets", period, "defaults [create: [:valid_at]]", ":valid_at",
           "must not be accepted as input", :error},
          {"mnesia", period, "defaults [:read]", ":context",
           "does not support temporal resources", :warning}
        ] do
      source =
        template
        |> String.replace("STORAGE", storage)
        |> String.replace("ATTRIBUTE", declaration)
        |> String.replace("ACTIONS", actions)

      assert [
               %{
                 line: line,
                 column: first,
                 end_column: last,
                 severity: ^severity,
                 message: message
               }
             ] =
               Diagnostics.check([{"period_attribute.spark", source}])

      text = Enum.at(String.split(source, "\n"), line - 1)
      assert binary_part(text, first, last - first) == expected
      assert message =~ reason

      if expected == "inclusive?" do
        assert text =~ "upper:"
      end
    end
  end

  test "temporal relationship warnings pinpoint omitted keys and mismatched tuple entries" do
    source = """
    spark 1
    resource SparkDiagnostics.TemporalKeys.Post do
      domain SparkDiagnostics.TemporalKeys
      storage ets
      attributes do uuid_primary_key :id end
      relationships do
        has_many :missing_keys, SparkDiagnostics.TemporalKeys.Comment
        has_many :wrong_target, SparkDiagnostics.TemporalKeys.Comment,
          temporal_keys: {nil, :wrong}
        has_one :second_nil, SparkDiagnostics.TemporalKeys.Comment, temporal_keys: {nil, nil}
      end
    end

    resource SparkDiagnostics.TemporalKeys.Comment do
      domain SparkDiagnostics.TemporalKeys
      storage ets
      temporal do attribute :comment_period end
      attributes do uuid_primary_key :id end
      relationships do
        belongs_to :wrong_source, SparkDiagnostics.TemporalKeys.Post do
          temporal_keys {:incorrect, :also_wrong}
        end
      end
    end
    """

    warnings =
      Diagnostics.check([{"temporal_keys.spark", source}])
      |> Enum.filter(&String.contains?(&1.message, "involves a temporal resource"))
      |> Enum.sort_by(&{&1.line, &1.column})

    assert Enum.map(warnings, fn warning ->
             %{line: line, column: first, end_column: last, severity: :warning} = warning
             text = Enum.at(String.split(source, "\n"), line - 1)
             token = binary_part(text, first, last - first)

             if token == "nil" do
               assert {first, 3} == List.last(:binary.matches(text, "nil"))
             end

             token
           end) == [":missing_keys", ":wrong", "nil", ":incorrect", ":also_wrong"]
  end

  test "multitenancy warnings underline the strategy or missing attribute reference" do
    template = """
    spark 1
    resource SparkDiagnostics.TenantFields.Post do
      domain SparkDiagnostics.TenantFields
      storage STORAGE
      attributes do uuid_primary_key :id end
      actions do defaults [:read] end
      multitenancy do
        CONFIG
      end
    end
    """

    for {storage, config, expected, reason} <- [
          {"ets", "strategy :attribute\n    attribute :tenant_typo", ":tenant_typo",
           "does not exist"},
          {"ets", "strategy :attribute", ":attribute", "no `attribute` is configured"},
          {"mnesia", "strategy :context", ":context", "Data layer does not support multitenancy"}
        ] do
      source = template |> String.replace("STORAGE", storage) |> String.replace("CONFIG", config)

      assert [
               %{
                 line: line,
                 column: first,
                 end_column: last,
                 severity: :warning,
                 message: message
               }
             ] =
               Diagnostics.check([{"tenant_fields.spark", source}])

      text = Enum.at(String.split(source, "\n"), line - 1)
      assert binary_part(text, first, last - first) == expected
      assert message =~ reason
    end
  end

  test "native read lookup errors underline the offending field in either option form" do
    for {lookup, token, message} <- [
          {"read :lookup do\n  get_by [:slug, :missing]\nend", ":missing",
           "is not a valid attribute, calculation or aggregate"},
          {"read :lookup, get_by: [:slug, :internal]", ":internal", "is not filterable"}
        ] do
      source = """
      spark 1
      resource SparkDiagnostics.ReadLookup do
        domain SparkDiagnostics.ReadLookups
        storage ets
        attributes do
          uuid_primary_key :id
          attribute :slug, :string
          attribute :internal, :string, filterable?: false
        end
        actions do
          defaults [read]
          #{lookup}
        end
      end
      """

      assert [%{severity: :error} = diagnostic] =
               Diagnostics.check([{"read_lookup.spark", source}])

      assert diagnostic.message =~ message
      line = source |> String.split("\n") |> Enum.at(diagnostic.line - 1)

      assert binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column) ==
               token
    end
  end

  test "upsert and action selection warnings underline invalid references" do
    source = """
    spark 1
    resource SparkDiagnostics.ActionReferences.Post do
      domain SparkDiagnostics.ActionReferences
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string, public?: true
      end
      actions do
        defaults [:read]
        create :overwrite do
          accept [:title]
          upsert? true
          upsert_identity :by_titel
          upsert_fields [:plain_typo]
          action_select [:title, :create_typo]
        end
        create :keep, upsert_fields: {:replace_all_except, [:excluded_typo]}
        create :replace do
          upsert_fields {:replace, [:replace]}
        end
        update :edit, action_select: [:update_typo]
      end
    end
    """

    diagnostics = Diagnostics.check([{"action_references.spark", source}])

    actual =
      diagnostics
      |> Enum.sort_by(&{&1.line, &1.column})
      |> Enum.map(fn diagnostic ->
        %{line: line, column: first, end_column: last, severity: :warning} = diagnostic
        text = Enum.at(String.split(source, "\n"), line - 1)
        token = binary_part(text, first, last - first)
        {index, _size} = List.last(:binary.matches(text, token))
        assert index == first
        token
      end)

    assert actual == [
             ":by_titel",
             ":plain_typo",
             ":create_typo",
             ":excluded_typo",
             ":replace",
             ":update_typo"
           ]
  end

  test "native interfaces report every invalid positional binding at its source" do
    source =
      [__DIR__, "fixtures", "domain_interfaces.spark"]
      |> Path.join()
      |> File.read!()
      |> String.replace("SparkExamples.Interface", "SparkDiagnostics.InterfaceArguments")
      |> String.replace("args [title]", "args [{:optional, :unaccepted}, :unknown]")
      |> String.replace("{:arg, :suffix}", "{:arg, :arg}")
      |> String.replace("(arg, suffix)", "(arg, :local_unknown)")
      |> String.replace(
        "attribute :title, :string, allow_nil?: false, public?: true",
        """
        attribute :title, :string, allow_nil?: false, public?: true
        attribute :unaccepted, :string
        """
      )

    diagnostics = Diagnostics.check([{"interface_args.spark", source}])

    assert Enum.map(diagnostics, fn diagnostic ->
             %{line: line, column: first, end_column: last, severity: :warning} = diagnostic
             text = Enum.at(String.split(source, "\n"), line - 1)
             binary_part(text, first, last - first)
           end)
           |> Enum.sort() == [":arg", ":local_unknown", ":unaccepted", ":unknown"]
  end

  test "interface lookup warnings underline invalid fields on the resource and domain" do
    source = """
    spark 1
    resource SparkDiagnostics.InterfaceLookup.Post do
      domain SparkDiagnostics.InterfaceLookup
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :internal, :string, filterable?: false
      end
      actions do defaults [read] end
      code_interface do
        define :find, action: :read, get_by: [:id, :missing]
      end
    end
    domain SparkDiagnostics.InterfaceLookup do
      resources do
        resource SparkDiagnostics.InterfaceLookup.Post do
          define :find do
            action :read
            get_by :internal
          end
        end
      end
    end
    """

    diagnostics = Diagnostics.check([{"interface_lookup.spark", source}])

    assert Enum.map(diagnostics, fn %{severity: :warning} = warning ->
             line = source |> String.split("\n") |> Enum.at(warning.line - 1)
             binary_part(line, warning.column, warning.end_column - warning.column)
           end)
           |> Enum.sort() == [":internal", ":missing"]
  end

  test "code interface warnings locate invalid transform targets and excluded positional arguments" do
    source = """
    spark 1
    resource SparkDiagnostics.InterfaceTransforms.Post do
      domain SparkDiagnostics.InterfaceTransforms
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string
        attribute :internal, :string
      end
      actions do
        defaults [read, create: [:title]]
      end
      calculations do
        calculate :headline, :string, expr(title <> arg(:suffix)) do
          argument :suffix, :string
        end
      end
      code_interface do
        define :publish do
          action :create
          args [:input]
          custom_input :input, :map do
            transform to: :internal
          end
        end
        define :conflicting do
          action :create
          exclude_inputs [:title]
          args [:title]
        end
      end
    end
    domain SparkDiagnostics.InterfaceTransforms do
      resources do
        resource SparkDiagnostics.InterfaceTransforms.Post do
          define_calculation :render do
            calculation :headline
            args [{:ref, :title}, :custom_suffix]
            custom_input :custom_suffix, :string do
              transform do
                to :typo
              end
            end
          end
        end
      end
    end
    """

    diagnostics = Diagnostics.check([{"interface_transforms.spark", source}])

    assert Enum.sort(
             Enum.map(diagnostics, fn %{severity: :warning} = warning ->
               line = source |> String.split("\n") |> Enum.at(warning.line - 1)
               token = binary_part(line, warning.column, warning.end_column - warning.column)
               {token, String.trim(line)}
             end)
           ) == [
             {":internal", "transform to: :internal"},
             {":title", "args [:title]"},
             {":typo", "to :typo"}
           ]
  end

  test "custom input warnings follow declaration order and underline unroutable targets" do
    source = """
    spark 1
    resource SparkDiagnostics.InterfaceOrder.Post do
      domain SparkDiagnostics.InterfaceOrder
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      actions do
        create :publish do accept [:title] end
      end
      calculations do
        calculate :caption, :string, expr(arg(:text)) do
          argument :text, :string
        end
      end
      code_interface do
        define :reverse do
          action :publish
          custom_input :stage, :string do transform to: :title end
          custom_input :body, :string do transform to: :stage end
          args [:body]
        end
        define :native_destination do
          action :publish
          custom_input :title, :string
          custom_input :body, :string do transform to: :title end
          args [:body]
        end
      end
    end
    domain SparkDiagnostics.InterfaceOrder do
      resources do
        resource SparkDiagnostics.InterfaceOrder.Post do
          define_calculation :stop do
            calculation :caption
            custom_input :body, :string do
              transform do
                to :unused
              end
            end
            custom_input :unused, :string
            args [:body]
          end
        end
      end
    end
    """

    lines = String.split(source, "\n")
    diagnostics = Diagnostics.check([{"interface_order.spark", source}])
    assert Enum.all?(diagnostics, &(&1.severity == :warning))

    warnings =
      for warning <- diagnostics do
        line = Enum.at(lines, warning.line - 1)
        token = binary_part(line, warning.column, warning.end_column - warning.column)
        assert warning.message =~ "Custom inputs are processed in declaration order"
        {token, String.trim(line)}
      end

    assert Enum.sort(warnings) == [
             {":stage", "custom_input :body, :string do transform to: :stage end"},
             {":unused", "to :unused"}
           ]

    corrected =
      source
      |> String.replace(
        "custom_input :stage, :string do transform to: :title end\n      custom_input :body, :string do transform to: :stage end",
        "custom_input :body, :string do transform to: :stage end\n      custom_input :stage, :string do transform to: :title end"
      )
      |> String.replace(
        "custom_input :unused, :string",
        "custom_input :unused, :string do transform to: :text end"
      )

    assert Diagnostics.check([{"interface_order.spark", corrected}]) == []
  end

  test "code interface warnings distinguish private action arguments from normal inputs" do
    source = """
    spark 1
    resource SparkDiagnostics.PrivateInterface.Post do
      domain SparkDiagnostics.PrivateInterface
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      actions do
        create :publish do
          accept [:title]
          argument :credential, :string, public?: false, allow_nil?: false
          change set_attribute(:title, arg(:credential))
        end
      end
      code_interface do
        define :via_position do
          action :publish
          args [:credential]
        end
        define :via_private_options do
          action :publish
          default_options [private_arguments: %{credential: "configured"}]
        end
      end
    end
    domain SparkDiagnostics.PrivateInterface do
      resources do
        resource SparkDiagnostics.PrivateInterface.Post do
          define :via_transform do
            action :publish
            args [:body]
            custom_input :body, :string do transform to: :credential end
          end
        end
      end
    end
    """

    diagnostics = Diagnostics.check([{"private_interface.spark", source}])
    lines = String.split(source, "\n")

    assert length(diagnostics) == 2

    assert diagnostics
           |> Enum.map(fn warning ->
             assert warning.severity == :warning
             assert warning.message =~ "private argument"
             line = Enum.at(lines, warning.line - 1)

             assert binary_part(line, warning.column, warning.end_column - warning.column) ==
                      ":credential"

             String.trim(line)
           end)
           |> Enum.sort() == [
             "args [:credential]",
             "custom_input :body, :string do transform to: :credential end"
           ]

    resource = SparkDiagnostics.PrivateInterface.Post
    assert {:ok, %{title: "configured"}} = apply(resource, :via_private_options, [])
  end

  test "private argument defaults underline public and unknown map keys" do
    source = """
    spark 1
    resource SparkDiagnostics.PrivateDefaults.Post do
      domain SparkDiagnostics.PrivateDefaults
      storage ets
      attributes do uuid_primary_key :id end
      actions do
        create :publish do
          accept []
          argument :locale, :string
          argument :credential, :string, public?: false
        end
      end
      code_interface do
        define :local, action: :publish, default_options: [private_arguments: %{locale: "en", credential: "ok"}]
      end
    end
    domain SparkDiagnostics.PrivateDefaults do
      resources do
        resource SparkDiagnostics.PrivateDefaults.Post do
          define :domain do
            action :publish
            default_options [private_arguments: %{:credential => "ok", :credental => "typo", "credential" => "wrong key type"}]
          end
        end
      end
    end
    """

    lines = String.split(source, "\n")
    diagnostics = Diagnostics.check([{"private_defaults.spark", source}])

    expected = %{
      "locale" =>
        "Argument :locale is public on action :publish and cannot be set using private_arguments.",
      ":credental" => "Unknown private argument :credental on action :publish.",
      ~s|"credential"| => ~s|Expected an atom key in private_arguments, got: "credential".|
    }

    assert length(diagnostics) == map_size(expected)

    found =
      for warning <- diagnostics do
        assert warning.severity == :warning
        line = Enum.at(lines, warning.line - 1)
        token = binary_part(line, warning.column, warning.end_column - warning.column)
        assert warning.message =~ Map.fetch!(expected, token)
        token
      end

    assert Enum.sort(found) == Enum.sort(Map.keys(expected))

    corrected =
      source
      |> String.replace(~s|locale: "en", |, "")
      |> String.replace(~s|, :credental => "typo", "credential" => "wrong key type"|, "")

    assert Diagnostics.check([{"private_defaults.spark", corrected}]) == []
  end

  test "private argument defaults warn on invalid literal values in resource and domain interfaces" do
    source = """
    spark 1
    resource SparkDiagnostics.PrivateDefaultValues.Post do
      domain SparkDiagnostics.PrivateDefaultValues
      storage ets
      attributes do uuid_primary_key :id end
      actions do
        create :publish do
          accept []
          argument :count, :integer, public?: false, constraints: [min: 1]
          argument :value, :boolean, public?: false, allow_nil?: false
          argument :secret, :integer, public?: false, sensitive?: true
        end
      end
      code_interface do
        define :local, action: :publish, default_options: [private_arguments: %{count: 0, value: nil}]
      end
    end
    domain SparkDiagnostics.PrivateDefaultValues do
      resources do
        resource SparkDiagnostics.PrivateDefaultValues.Post do
          define :via_domain do
            action :publish
            default_options [private_arguments: %{:count => "2", :value => true, :secret => "private example"}]
          end
        end
      end
    end
    """

    lines = String.split(source, "\n")

    expected = %{
      "0" =>
        "Invalid default for private argument :count on action :publish: must be greater than or equal to 1",
      "nil" => "Invalid default for private argument :value on action :publish: must not be nil",
      ~s|"private example"| =>
        "Invalid default for private argument :secret on action :publish: is invalid"
    }

    diagnostics = Diagnostics.check([{"private_default_values.spark", source}])
    assert length(diagnostics) == map_size(expected)

    found =
      for warning <- diagnostics do
        assert warning.severity == :warning
        line = Enum.at(lines, warning.line - 1)
        token = binary_part(line, warning.column, warning.end_column - warning.column)
        assert warning.message =~ Map.fetch!(expected, token)
        refute warning.message =~ "private example"
        token
      end

    assert Enum.sort(found) == Enum.sort(Map.keys(expected))

    corrected =
      source
      |> String.replace(
        "SparkDiagnostics.PrivateDefaultValues",
        "SparkDiagnostics.ValidPrivateDefaultValues"
      )
      |> String.replace("count: 0, value: nil", "count: 1, value: true")
      |> String.replace(~s|:secret => "private example"|, ":secret => 1")

    assert Diagnostics.check([{"private_default_values.spark", corrected}]) == []
    assert {:ok, %{id: _}} = apply(SparkDiagnostics.ValidPrivateDefaultValues.Post, :local, [])
    assert {:ok, %{id: _}} = apply(SparkDiagnostics.ValidPrivateDefaultValues, :via_domain, [])
  end

  test "an explicit extension with a missing dependency is diagnosed at its selection" do
    source = """
    spark 1
    resource SparkDiagnostics.UnavailableExtension do
      storage embedded
      use_options extensions: [#{inspect(MissingProviderDependency)}]
      attributes do attribute :title, :string end
    end
    """

    assert [%{severity: :error, line: 4, column: first, end_column: last, message: message}] =
             Diagnostics.check([{"unavailable_extension.spark", source}],
               extensions: [resource: [MissingProviderDependency]]
             )

    line = source |> String.split("\n") |> Enum.at(3)
    assert binary_part(line, first, last - first) == inspect(MissingProviderDependency)

    assert message =~
             "requires unavailable Spark extensions: Ash.SparkFile.UninstalledUseOptionDependency"
  end

  test "use options locate each invalid provider and still compile valid sibling providers" do
    source = """
    spark 1
    resource SparkDiagnostics.ExplicitProviderRoles.Post do
      domain SparkDiagnostics.ExplicitProviderRoles
      use_options data_layer: Ash.Policy.Authorizer, extensions: [#{inspect(CatalogExtension)}, SparkDiagnostics.MissingProvider, Ash]
      use_options do
        authorizers [Ash.DataLayer.Ets]
        simple_notifiers [Ash.DataLayer.Ets]
      end
      attributes do uuid_primary_key :id end
      catalog do queries do limit 3 end end
    end
    """

    lines = String.split(source, "\n")

    findings =
      for entry <- Diagnostics.check([{"provider_roles.spark", source}]) do
        line = Enum.at(lines, entry.line - 1)
        spelling = binary_part(line, entry.column, entry.end_column - entry.column)
        {entry.severity, spelling, entry.message}
      end

    assert [
             {:error, "Ash.Policy.Authorizer",
              "Provider Ash.Policy.Authorizer for :data_layer must implement Ash.DataLayer."},
             {:error, "SparkDiagnostics.MissingProvider",
              "Provider SparkDiagnostics.MissingProvider for :extensions is unavailable."},
             {:error, "Ash", "Provider Ash for :extensions must implement Spark.Dsl.Extension."},
             {:warning, "Ash.DataLayer.Ets",
              "Provider Ash.DataLayer.Ets for :authorizers must implement Ash.Authorizer."},
             {:warning, "Ash.DataLayer.Ets",
              "Provider Ash.DataLayer.Ets for :simple_notifiers must implement Ash.Notifier."}
           ] == findings

    corrected =
      source
      |> String.replace("data_layer: Ash.Policy.Authorizer", "data_layer: Ash.DataLayer.Ets")
      |> String.replace(", SparkDiagnostics.MissingProvider, Ash", "")
      |> String.replace("authorizers [Ash.DataLayer.Ets]", "authorizers []")
      |> String.replace("simple_notifiers [Ash.DataLayer.Ets]", "simple_notifiers []")

    assert Diagnostics.check([{"provider_roles.spark", corrected}]) == []

    assert Spark.Dsl.Extension.get_opt(
             SparkDiagnostics.ExplicitProviderRoles.Post,
             [:catalog, :queries],
             :limit
           ) == 3
  end

  test "native use option errors point to the supplied values in inline and block forms" do
    for {body, expected} <- [
          {~s|use_options data_layer: embedded, primary_read_warning?: "false", embed_nil_values?: :yes|,
           [{~s|"false"|, ":primary_read_warning?"}, {":yes", ":embed_nil_values?"}]},
          {"""
           use_options do
             data_layer embedded
             primary_read_warning? "false"
             simple_notifiers [1]
           end
           """, [{~s|"false"|, ":primary_read_warning?"}, {"[1]", ":simple_notifiers"}]}
        ] do
      source = """
      spark 1
      resource SparkDiagnostics.NativeUseOptionResource do
        #{body}
        attributes do attribute :title, :string end
      end
      """

      lines = String.split(source, "\n")
      diagnostics = Diagnostics.check([{"native_use_options_resource.spark", source}])
      assert length(diagnostics) == length(expected)

      for {diagnostic, {token, option}} <- Enum.zip(diagnostics, expected) do
        line = Enum.at(lines, diagnostic.line - 1)
        assert diagnostic.severity == :error
        assert diagnostic.message =~ option

        assert binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column) ==
                 token
      end
    end

    source = """
    spark 1
    domain SparkDiagnostics.NativeUseOptionDomain do
      use_options validate_config_inclusion?: :oops
    end
    """

    assert [%{severity: :error, line: 3, column: start, end_column: finish, message: message}] =
             Diagnostics.check([{"native_use_options_domain.spark", source}])

    assert binary_part(Enum.at(String.split(source, "\n"), 2), start, finish - start) == ":oops"
    assert message =~ ":validate_config_inclusion?"

    assert Diagnostics.check([
             {"native_use_options_domain.spark", String.replace(source, ":oops", "false")}
           ]) == []
  end

  test "code interface private default warnings point to the constant supplying the invalid input" do
    for {declaration, token, reason} <- [
          {"default_options @defaults", "@defaults", "must be greater than or equal to 1"},
          {"default_options [private_arguments: @private]", "@private",
           "must be greater than or equal to 1"},
          {"default_options [private_arguments: %{count: @minimum}]", "@minimum",
           "must be greater than or equal to 1"},
          {"default_options [private_arguments: @unknown]", "@unknown",
           "Unknown private argument"},
          {"default_options [private_arguments: %{@count => 0}]", "0",
           "must be greater than or equal to 1"},
          {"default_options [private_arguments: %{@typo => 1}]", "@typo",
           "Unknown private argument"}
        ] do
      source = """
      spark 1
      resource SparkDiagnostics.ConstantPrivateDefaults.Post do
        @minimum 0
        @private %{count: @minimum}
        @defaults [private_arguments: @private]
        @unknown %{:cont => 1}
        @count :count
        @typo :cont
        domain SparkDiagnostics.ConstantPrivateDefaults
        storage ets
        attributes do uuid_primary_key :id end
        actions do
          create :publish do
            accept []
            argument :count, :integer, public?: false, constraints: [min: 1]
          end
        end
        code_interface do
          define :local do
            action :publish
            #{declaration}
          end
        end
      end
      """

      assert [
               %{
                 severity: :warning,
                 line: line,
                 column: first,
                 end_column: last,
                 message: message
               }
             ] =
               Diagnostics.check([{"constant_private_defaults.spark", source}])

      text = source |> String.split("\n") |> Enum.at(line - 1)
      assert binary_part(text, first, last - first) == token
      assert String.trim(text) == declaration
      assert message =~ reason
    end
  end

  test "invalid interface defaults underline the option keys in both declaration forms" do
    source = """
    spark 1
    resource SparkDiagnostics.DefaultOptions.Post do
      domain SparkDiagnostics.DefaultOptions
      storage ets
      attributes do uuid_primary_key :id end
      actions do defaults [read, create: []] end
      code_interface do
        define :index, action: :read, default_options: [limt: 1, page: [count: 1]]
      end
    end
    domain SparkDiagnostics.DefaultOptions do
      resources do
        resource SparkDiagnostics.DefaultOptions.Post do
          define :lookup do
            action :read
            default_options [query: [limt: 2], stream_options: [batch_size: :invalid]]
          end
        end
      end
    end
    """

    assert Enum.map(Diagnostics.check([{"default_options.spark", source}]), fn
             %{severity: :warning, line: line, column: first, end_column: last} ->
               text = source |> String.split("\n") |> Enum.at(line - 1)
               binary_part(text, first, last - first)
           end)
           |> Enum.sort() == ~w(batch_size count limt limt)
  end

  test "default query feedback locates references using the interface target resource" do
    source = """
    spark 1
    resource SparkDiagnostics.DefaultQuery.Post do
      domain SparkDiagnostics.DefaultQuery
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string, public?: true
      end
      actions do defaults [read] end
      code_interface do
        define :index, action: :read, default_options: [query: [sort: [:bad_sort], load: [:bad_load]]]
      end
    end
    domain SparkDiagnostics.DefaultQuery do
      resources do
        resource SparkDiagnostics.DefaultQuery.Post do
          define :index do
            action :read
            default_options [query: [select: [:bad_select, %{title: true}], filter: [bad_filter: true]]]
          end
        end
      end
    end
    """

    assert Enum.map(Diagnostics.check([{"default_query.spark", source}]), fn
             %{severity: :error, line: line, column: first, end_column: last} ->
               text = source |> String.split("\n") |> Enum.at(line - 1)
               binary_part(text, first, last - first)
           end)
           |> Enum.sort() == ~w(:bad_load :bad_select :bad_sort bad_filter select)
  end

  test "default query aggregates validate each expression in the related resource" do
    source =
      __DIR__
      |> Path.join("fixtures/prepared_aggregate.spark")
      |> File.read!()
      |> String.replace("SparkExamples.PreparedAggregate", "SparkDiagnostics.DefaultAggregate")
      |> String.replace(
        "  actions do",
        """
          code_interface do
            define :index do
              action :read
              default_options [query: [
                aggregate: {:matches, :count, :children, [
                  query: [filter: expr(label == parent(title))]
                ]},
                aggregate: {:other_matches, :count, SparkDiagnostics.DefaultAggregate.Child, [
                  query: [filter: expr(contains(label, "other"))]
                ]}
              ]]
            end
          end

          actions do
        """
        |> String.trim_trailing(),
        global: false
      )

    assert [] = Diagnostics.check([{"default_aggregate.spark", source}])

    invalid =
      source
      |> String.replace("label == parent(title)", "lable == parent(title)", global: false)
      |> String.replace("contains(label", "contians(label", global: false)

    diagnostics = Diagnostics.check([{"default_aggregate.spark", invalid}])

    assert for(
             %{severity: :error, line: line, column: first, end_column: last} <- diagnostics,
             do: binary_part(Enum.at(String.split(invalid, "\n"), line - 1), first, last - first)
           ) == ~w(lable contians)

    assert length(diagnostics) == 2

    invalid_option =
      String.replace(
        source,
        ~s/contains(label, "other")/,
        ~s/not is_nil(string_split(label, " ", trm?: true))/
      )

    assert [%{severity: :warning, line: line, column: first, end_column: last, message: message}] =
             Diagnostics.check([{"default_aggregate.spark", invalid_option}])

    assert message =~ "Unknown option `trm?` for expression function `string_split`"

    assert binary_part(Enum.at(String.split(invalid_option, "\n"), line - 1), first, last - first) ==
             "trm?"
  end

  test "prepared query diagnostics isolate each option when field spellings repeat" do
    source = """
    spark 1
    resource SparkDiagnostics.PreparedQuery.Post do
      domain SparkDiagnostics.PreparedQuery
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string, public?: true
      end
      actions do
        defaults [:read]
        read :summary do
          prepare build(
            filter: [titel: "one"],
            sort: [:titel],
            load: [:titel],
            sort: [:titel],
            filter: [titel: "two"],
            strict_load: [:titel]
          )
        end
      end
    end
    """

    expected = [
      {"filter", "titel"},
      {"sort", ":titel"},
      {"load", ":titel"},
      {"sort", ":titel"},
      {"filter", "titel"},
      {"strict_load", ":titel"}
    ]

    lines = String.split(source, "\n")

    actual =
      for %{severity: :error, line: line, column: first, end_column: last} <-
            Enum.sort_by(
              Diagnostics.check([{"prepared_query.spark", source}]),
              &{&1.line, &1.column}
            ) do
        text = Enum.at(lines, line - 1)
        [option, _] = String.split(String.trim(text), ":", parts: 2)
        {option, binary_part(text, first, last - first)}
      end

    assert actual == expected
  end

  test "a shared preparation keeps one source range per option after pipeline expansion" do
    source = """
    spark 1
    resource SparkDiagnostics.PreparedPipeline.Post do
      domain SparkDiagnostics.PreparedPipeline
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      pipelines do
        pipeline :fields do
          prepare build(sort: [:titel], load: [:titel])
        end
      end
      actions do
        defaults [:read]
        read :first do pipe_through :fields end
        read :second do pipe_through :fields end
      end
    end
    """

    line = Enum.at(String.split(source, "\n"), 10)

    expected =
      Enum.map(:binary.matches(line, ":titel"), fn {column, length} ->
        {column, column + length}
      end)

    actual =
      Enum.map(Diagnostics.check([{"prepared_pipeline.spark", source}]), fn diagnostic ->
        assert %{severity: :error, line: 11, column: first, end_column: last} = diagnostic
        {first, last}
      end)

    assert Enum.sort(actual) == expected
  end

  test "sort input errors locate the field inside the authored string" do
    source = ~S"""
    spark 1
    resource SparkDiagnostics.SortInputStrings.Post do
      domain SparkDiagnostics.SortInputStrings
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string, public?: true
        attribute :"🍕", :string, public?: true
      end
      relationships do
        belongs_to :parent, __MODULE__, public?: true
      end
      actions do
        defaults [:read]
        read :summary do
          prepare build(sort_input: "title,-titel")
          prepare build(sort_input: "🍕,++titl")
          prepare build(sort_input: ["title", "--parent.tite"])
        end
      end
      code_interface do
        define :index, action: :read,
          default_options: [query: [sort_input: "title,-tit\u0065lx"]]
      end
    end
    """

    lines = String.split(source, "\n")
    expected = ["titel", "titl", "tite", ~S(tit\u0065lx)]

    diagnostics =
      Diagnostics.check([{"sort_input_strings.spark", source}])
      |> Enum.sort_by(&{&1.line, &1.column})

    assert length(diagnostics) == length(expected)

    for {%{severity: :error, line: line, column: first, end_column: last, message: message},
         token} <-
          Enum.zip(diagnostics, expected) do
      text = Enum.at(lines, line - 1)
      [{offset, length}] = :binary.matches(text, token)
      assert first == Ash.SparkFile.Parser.utf16_length(binary_part(text, 0, offset))
      assert last == Ash.SparkFile.Parser.utf16_length(binary_part(text, 0, offset + length))
      assert message =~ "No such field"
    end
  end

  test "deselect warns on each unknown attribute and preserves Ash's query behavior" do
    source = """
    spark 1
    resource SparkDiagnostics.Deselect.Post do
      domain SparkDiagnostics.Deselect
      storage ets
      ets do private? true end
      attributes do
        uuid_primary_key :id
        attribute :title, :string
        attribute :body, :string
      end
      actions do
        defaults [:read, create: [:title, :body]]
        read :summary do
          prepare build(deselect: [:title, :id], deselect: [:body])
        end
      end
      code_interface do
        define :summarize, action: :read, default_options: [query: [deselect: [:title, :id], deselect: [:body]]]
      end
    end
    """

    invalid =
      source
      |> String.replace("SparkDiagnostics.Deselect", "SparkDiagnostics.DeselectInvalid")
      |> String.replace("deselect: [:title, :id]", "deselect: [:titel]")
      |> String.replace("deselect: [:body]", "deselect: [:bodu]")

    diagnostics = Diagnostics.check([{"deselect.spark", invalid}])
    lines = String.split(invalid, "\n")

    assert Enum.map(Enum.sort_by(diagnostics, &{&1.line, &1.column}), fn diagnostic ->
             assert %{severity: :warning, line: line, column: first, end_column: last} =
                      diagnostic

             token = binary_part(Enum.at(lines, line - 1), first, last - first)
             assert diagnostic.message == "Unknown attribute #{token} in deselect."
             token
           end) == [":titel", ":bodu", ":titel", ":bodu"]

    assert [] = Diagnostics.check([{"deselect.spark", source}])
    resource = SparkDiagnostics.Deselect.Post

    native_resource = SparkDiagnostics.DeselectNative.Post

    native_modules =
      Code.compile_string("""
      defmodule SparkDiagnostics.DeselectNative.Post do
        use Ash.Resource, domain: SparkDiagnostics.DeselectNative, data_layer: Ash.DataLayer.Ets

        ets do
          private? true
        end

        attributes do
          uuid_primary_key :id
          attribute :title, :string
          attribute :body, :string
        end

        actions do
          defaults [:read, create: [:title, :body]]
        end

        code_interface do
          define :summarize, action: :read,
            default_options: [query: [deselect: [:title, :id], deselect: [:body]]]
        end
      end

      defmodule SparkDiagnostics.DeselectNative do
        use Ash.Domain, validate_config_inclusion?: false

        resources do
          resource SparkDiagnostics.DeselectNative.Post
        end
      end
      """)

    on_exit(fn ->
      generated = [
        resource,
        SparkDiagnostics.Deselect,
        SparkDiagnostics.DeselectInvalid.Post,
        SparkDiagnostics.DeselectInvalid
      ]

      for module <- generated ++ Enum.map(native_modules, &elem(&1, 0)) do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    record = Ash.create!(resource, %{title: "Spark", body: "Ash"})

    assert [native] =
             resource
             |> Ash.Query.deselect([:title, :id])
             |> Ash.Query.deselect([:body])
             |> Ash.read!()

    assert %{id: id, title: %Ash.NotLoaded{}, body: %Ash.NotLoaded{}} = native
    assert id == record.id

    assert [prepared] = Ash.read!(resource, action: :summary)
    assert {:ok, [defaults]} = apply(resource, :summarize, [])
    assert Map.take(prepared, [:id, :title, :body]) == Map.take(native, [:id, :title, :body])
    Ash.create!(native_resource, %{title: "Spark", body: "Ash"})
    assert {:ok, [native_defaults]} = apply(native_resource, :summarize, [])

    assert %{id: ^id, title: %Ash.NotLoaded{}, body: %Ash.NotLoaded{}} = defaults
    assert %{title: %Ash.NotLoaded{}, body: %Ash.NotLoaded{}} = native_defaults
  end

  test "native enum list errors underline the invalid atom in either option form" do
    for define <- [
          "define :index, action: :read, functions: [:action, :typo]",
          "define :index do\naction :read\nfunctions [:action, :typo]\nend"
        ] do
      source = """
      spark 1
      resource SparkDiagnostics.InterfaceFunctions.Post do
        domain SparkDiagnostics.InterfaceFunctions
        storage ets
        attributes do uuid_primary_key :id end
        actions do defaults [read] end
        code_interface do
          #{define}
        end
      end
      """

      assert [%{severity: :error, line: line, column: first, end_column: last, message: message}] =
               Diagnostics.check([{"functions.spark", source}])

      assert message =~ "expected one of"
      text = source |> String.split("\n") |> Enum.at(line - 1)
      assert binary_part(text, first, last - first) == ":typo"
    end
  end

  test "native constrained list failures underline the exact member in inline and nested options" do
    for {attribute, value} <- [
          {"attribute :elapsed, :duration, constraints: [signs: [:positive, :unknown]]",
           ":unknown"},
          {"attribute :elapsed, :duration do\nconstraints [signs: [:positive, :unknown]]\nend",
           ":unknown"},
          {"attribute :elapsed, {:array, :duration}, constraints: [items: [signs: [:positive, :unknown]]]",
           ":unknown"},
          {"attribute :elapsed, :duration, constraints: [units: [:day, :fortnight]]",
           ":fortnight"}
        ] do
      source = """
      spark 1
      resource SparkDiagnostics.DurationOptions.Post do
        domain SparkDiagnostics.DurationOptions
        storage ets
        attributes do
          uuid_primary_key :id
          #{attribute}
        end
      end
      """

      assert [%{severity: :error, line: line, column: first, end_column: last, message: message}] =
               Diagnostics.check([{"duration_options.spark", source}])

      assert message =~ "expected one of"
      text = source |> String.split("\n") |> Enum.at(line - 1)
      assert binary_part(text, first, last - first) == value
    end
  end

  test "new type list constraints are checked at their declaration even without consumers" do
    for {subtype, constraints, member} <- [
          {":duration", "[signs: [:positive, :unknown]]", ":unknown"},
          {":duration", "[units: [:day, :fortnight]]", ":fortnight"},
          {"{:array, :duration}", "[items: [signs: [:positive, :unknown]]]", ":unknown"}
        ],
        used? <- [false, true] do
      source = """
      spark 1
      new_type SparkDiagnostics.NewTypeList.Elapsed do
        subtype_of #{subtype}
        constraints #{constraints}
      end
      """

      source =
        if used? do
          source <>
            """
            resource SparkDiagnostics.NewTypeList.Post do
              domain SparkDiagnostics.NewTypeList
              storage ets
              attributes do
                uuid_primary_key :id
                attribute :elapsed, SparkDiagnostics.NewTypeList.Elapsed
              end
            end
            """
        else
          source
        end

      assert [%{severity: :error, line: 4, column: first, end_column: last, message: message}] =
               Diagnostics.check([{"new_type_lists.spark", source}])

      assert message =~ "expected one of"

      assert source |> String.split("\n") |> Enum.at(3) |> binary_part(first, last - first) ==
               member
    end
  end

  test "new type list constraints accept scalar shorthand and list values from the subtype schema" do
    source = """
    spark 1
    new_type SparkDiagnostics.NewTypeList.ValidElapsed do
      subtype_of :duration
      constraints [units: :day_time, signs: [:positive, :zero]]
    end
    """

    assert [] == Diagnostics.check([{"valid_new_type_lists.spark", source}])
  end

  test "new type scalar constraint errors underline the value in both option forms" do
    for {declaration, value, explanation} <- [
          {"""
           new_type SparkDiagnostics.ScalarConstraint.BadMin do
             subtype_of :integer
             constraints [min: "ten", max: 10]
           end
           """, ~s("ten"), "must be an integer"},
          {"""
           new_type SparkDiagnostics.ScalarConstraint.BadLength subtype_of: :string, constraints: [min_length: -1]
           """, "-1", "non negative integer"},
          {"""
           new_type SparkDiagnostics.ScalarConstraint.BadCount do
             subtype_of :string
             constraints [length_count: :lines]
           end
           """, ":lines", "expected one of"},
          {"""
           new_type SparkDiagnostics.ScalarConstraint.BadRange do
             subtype_of :range
             constraints [inner_constraints: [min: 1.5], inner_type: :integer]
           end
           """, "1.5", "must be an integer"}
        ] do
      source = "spark 1\n" <> declaration

      assert [%{severity: :error, line: line, column: first, end_column: last, message: message}] =
               Diagnostics.check([{"new_type_scalars.spark", source}])

      assert message =~ explanation

      assert source |> String.split("\n") |> Enum.at(line - 1) |> binary_part(first, last - first) ==
               value
    end
  end

  test "new type scalar constraints accept values coerced by the native subtype validator" do
    source = """
    spark 1
    new_type SparkDiagnostics.ScalarConstraint.Money do
      subtype_of :decimal
      constraints [min: "1.25"]
    end
    resource SparkDiagnostics.ScalarConstraint.Account do
      domain SparkDiagnostics.ScalarConstraint
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :balance, SparkDiagnostics.ScalarConstraint.Money
      end
    end
    """

    assert [] == Diagnostics.check([{"new_type_decimal.spark", source}])
  end

  test "new type range initialization errors identify the authored bound or grid option" do
    for {subtype, constraints, value, explanation} <- [
          {":range", "[inner_type: :integer, lower: [inclusive?: false]]", "false",
           "its lower bound is inclusive"},
          {"{:array, :range}", "[items: [inner_type: :date, upper: [inclusive?: true]]]", "true",
           "its upper bound is exclusive"},
          {":range", "[inner_type: :integer, resolution: 0]", "0", "a positive integer"},
          {":range", "[inner_type: :integer, resolution: 2, upper: [limit: 3]]", "3",
           "not on the resolution's grid"},
          {":range", ~s([inner_type: :integer, lower: [limit: "low"]]), ~s("low"),
           "not a value of the inner type"},
          {":range", "[inner_type: :date, resolution: duration(month: 1)]", "duration(month: 1)",
           "needs an anchor"},
          {":range", "[inner_type: :date, anchor: ~D[2026-02-01]]", "~D[2026-02-01]",
           "an anchor needs a resolution"}
        ] do
      source = """
      spark 1
      new_type SparkDiagnostics.RangeConstraint.Invalid do
        subtype_of #{subtype}
        constraints #{constraints}
      end
      """

      assert [%{severity: :error, line: 4, column: first, end_column: last, message: message}] =
               Diagnostics.check([{"invalid_range_constraint.spark", source}])

      assert message =~ explanation

      assert source |> String.split("\n") |> Enum.at(3) |> binary_part(first, last - first) ==
               value
    end
  end

  test "new type range diagnostics preserve native constraints that initialize successfully" do
    source = """
    spark 1
    new_type SparkDiagnostics.RangeConstraint.IntegerInterval do
      subtype_of :range
      constraints [inner_type: :integer, lower: [inclusive?: true], upper: [inclusive?: false]]
    end

    new_type SparkDiagnostics.RangeConstraint.DateTimeInterval do
      subtype_of :range
      constraints [inner_type: :utc_datetime_usec, lower: [inclusive?: false]]
    end
    """

    assert [] == Diagnostics.check([{"valid_range_constraints.spark", source}])
  end

  test "native range errors underline the authored constraint in resource entities" do
    for {declaration, value, explanation} <- [
          {"""
           attributes do
             uuid_primary_key :id
             attribute :window, :range,
               constraints: [inner_type: :integer, lower: [inclusive?: false]]
           end
           """, "false", "its lower bound is inclusive"},
          {"""
           attributes do
             uuid_primary_key :id
             attribute :windows, {:array, :range} do
               constraints [items: [inner_type: :date, upper: [inclusive?: true]]]
             end
           end
           """, "true", "its upper bound is exclusive"},
          {"""
           attributes do uuid_primary_key :id end
           actions do
             read :recent do
               argument :window, :range do
                 constraints [inner_type: :integer, resolution: 0]
               end
             end
           end
           """, "0", "a positive integer"}
        ] do
      source = """
      spark 1
      resource SparkDiagnostics.RangeConstraint.Resource do
        domain SparkDiagnostics.RangeConstraint
        storage ets
        #{declaration}
      end
      """

      assert [%{severity: :error, line: line, column: first, end_column: last, message: message}] =
               Diagnostics.check([{"resource_range_constraint.spark", source}])

      assert message =~ explanation

      assert source |> String.split("\n") |> Enum.at(line - 1) |> binary_part(first, last - first) ==
               value
    end
  end

  test "range diagnostics follow the initialized branch of unions and composite fields" do
    for {type, constraints, bad_line} <- [
          {":union",
           """
           types: [
             earlier: [type: :range, constraints: [inner_type: :integer, lower: [inclusive?: false]]],
             later: [type: :range, constraints: [inner_type: :date, lower: [inclusive?: false]]]
           ]
           """, "later:"},
          {":map",
           """
           fields: [
             deferred: [type: :range, init?: false, constraints: [inner_type: :integer, lower: [inclusive?: false]]],
             scheduled: [type: {:array, :range}, constraints: [items: [inner_type: :date, lower: [inclusive?: false]]]]
           ]
           """, "scheduled:"},
          {":union",
           """
           types: [
             nested: [type: :union, constraints: [types: [
               later: [type: :range, constraints: [inner_type: :integer, lower: [inclusive?: false]]]
             ]]]
           ]
           """, "later:"}
        ],
        wrapper <- [:resource, :new_type] do
      declaration =
        case wrapper do
          :resource ->
            """
            resource SparkDiagnostics.NestedRange.Resource do
              domain SparkDiagnostics.NestedRange
              storage ets
              attributes do
                uuid_primary_key :id
                attribute :window, #{type}, constraints: [#{constraints}]
              end
            end
            """

          :new_type ->
            """
            new_type SparkDiagnostics.NestedRange.Window do
              subtype_of #{type}
              constraints [#{constraints}]
            end
            """
        end

      source = "spark 1\n" <> declaration

      assert [%{severity: :error, line: line, column: first, end_column: last, message: message}] =
               Diagnostics.check([{"nested_range_constraint.spark", source}])

      text = source |> String.split("\n") |> Enum.at(line - 1)
      assert binary_part(text, first, last - first) == "false"
      assert text =~ bad_line
      assert message =~ "its lower bound is inclusive"
    end
  end

  test "range diagnostics leave union arms with deferred initialization alone" do
    source = """
    spark 1
    resource SparkDiagnostics.NestedRange.Valid do
      domain SparkDiagnostics.NestedRange
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :window, :union, constraints: [types: [
          deferred: [type: :range, init?: false, constraints: [inner_type: :integer, lower: [inclusive?: false]]],
          fallback: [type: :string]
        ]]
      end
    end
    """

    assert [] == Diagnostics.check([{"deferred_range_constraint.spark", source}])
  end

  test "range diagnostics follow a source new type chain to its constraints" do
    types = """
    spark 1
    new_type SparkDiagnostics.InheritedRange.Base do
      subtype_of :range
      constraints [inner_type: :integer]
    end
    new_type SparkDiagnostics.InheritedRange.Window subtype_of: SparkDiagnostics.InheritedRange.Base
    """

    for declaration <- [
          """
          resource SparkDiagnostics.InheritedRange.Resource do
            domain SparkDiagnostics.InheritedRange
            storage ets
            attributes do
              uuid_primary_key :id
              attribute :window, SparkDiagnostics.InheritedRange.Window,
                constraints: [lower: [inclusive?: false]]
            end
          end
          """,
          """
          resource SparkDiagnostics.InheritedRange.Resource do
            domain SparkDiagnostics.InheritedRange
            storage ets
            attributes do
              uuid_primary_key :id
              attribute :window, :union, constraints: [types: [
                slot: [type: SparkDiagnostics.InheritedRange.Window, constraints: [lower: [inclusive?: false]]]
              ]]
            end
          end
          """,
          """
          new_type SparkDiagnostics.InheritedRange.Narrow do
            subtype_of SparkDiagnostics.InheritedRange.Window
            constraints [lower: [inclusive?: false]]
          end
          """
        ] do
      source = "spark 1\n" <> declaration

      assert [
               %{
                 file: "window.spark",
                 severity: :error,
                 line: line,
                 column: first,
                 end_column: last,
                 message: message
               }
             ] = Diagnostics.check([{"types.spark", types}, {"window.spark", source}])

      text = source |> String.split("\n") |> Enum.at(line - 1)
      assert binary_part(text, first, last - first) == "false"
      assert message =~ "its lower bound is inclusive"
    end
  end

  test "native new type precedence and lazy initialization govern inherited range diagnostics" do
    for {name, options} <- [
          {"Fixed", "constraints [inner_type: :integer, lower: [inclusive?: true]]"},
          {"Deferred", "lazy_init? true\nconstraints [inner_type: :integer]"}
        ] do
      source = """
      spark 1
      new_type SparkDiagnostics.FixedRange.#{name} do
        subtype_of :range
        #{options}
      end
      resource SparkDiagnostics.FixedRange.Resource do
        domain SparkDiagnostics.FixedRange
        storage ets
        attributes do
          uuid_primary_key :id
          attribute :window, SparkDiagnostics.FixedRange.#{name}, constraints: [lower: [inclusive?: false]]
        end
      end
      """

      assert [] == Diagnostics.check([{"fixed_range.spark", source}])
    end
  end

  test "native range errors from host types point to the authored constraint value" do
    for {type, constraints, expected} <- [
          {inspect(HostRange), "[lower: [inclusive?: false]]", "false"},
          {":union",
           "[types: [window: [type: #{inspect(HostRange)}, constraints: [lower: [inclusive?: false]]]]]",
           "false"},
          {inspect(HostFixedInvalidRange), "[lower: [inclusive?: true]]", "attribute"}
        ] do
      source = """
      spark 1
      resource SparkDiagnostics.HostType.Widget do
        domain SparkDiagnostics.HostType
        storage ets
        attributes do
          uuid_primary_key :id
          attribute :window, #{type}, constraints: #{constraints}
        end
      end
      """

      assert [%{severity: :error, line: line, column: first, end_column: last, message: message}] =
               Diagnostics.check([{"host_range_constraint.spark", source}])

      assert source |> String.split("\n") |> Enum.at(line - 1) |> binary_part(first, last - first) ==
               expected

      assert message =~ "its lower bound is inclusive"
    end
  end

  test "native range diagnostics retain the failing union arm and composite field" do
    host = inspect(HostRange)

    for {type, options, failed} <- [
          {":union",
           """
           types: [
             earlier: [type: #{host}, constraints: [lower: [inclusive?: false]]],
             later: [type: #{host}, constraints: [lower: [inclusive?: false]]]
           ]
           """, "later:"},
          {":map",
           """
           fields: [
             deferred: [type: #{host}, init?: false, constraints: [lower: [inclusive?: false]]],
             selected: [type: {:array, #{host}}, constraints: [items: [lower: [inclusive?: false]]]]
           ]
           """, "selected:"}
        ] do
      source = """
      spark 1
      resource SparkDiagnostics.HostNestedType.Widget do
        domain SparkDiagnostics.HostNestedType
        storage ets
        attributes do
          uuid_primary_key :id
          attribute :window, #{type}, constraints: [#{options}]
        end
      end
      """

      assert [%{severity: :error, line: line, column: first, end_column: last, message: message}] =
               Diagnostics.check([{"duplicate_host_range_constraint.spark", source}])

      text = source |> String.split("\n") |> Enum.at(line - 1)
      assert binary_part(text, first, last - first) == "false"
      assert text =~ failed
      assert message =~ "its lower bound is inclusive"
    end
  end

  test "native scalar constraint errors underline the authored value in either option form" do
    for {attribute, token, reason} <- [
          {~s(attribute :count, :integer, constraints: [min: "ten"]), ~s("ten"),
           "must be an integer"},
          {"""
           attribute :counts, {:array, :integer} do
             constraints [items: [max: 2.5]]
           end
           """, "2.5", "must be an integer"},
          {"""
           attribute :title, :string do
             constraints [min_length: -1]
           end
           """, "-1", "expected non negative integer"},
          {"attribute :count, #{inspect(HostConstrainedInteger)}, constraints: [threshold: :low]",
           ":low", "expected integer"}
        ] do
      source = """
      spark 1
      resource SparkDiagnostics.NativeTypeConstraint.Post do
        domain SparkDiagnostics.NativeTypeConstraint
        storage ets
        attributes do
          uuid_primary_key :id
          #{attribute}
        end
      end
      """

      assert [%{severity: :error, line: line, column: first, end_column: last, message: message}] =
               Diagnostics.check([{"native_scalar_constraint.spark", source}])

      text = source |> String.split("\n") |> Enum.at(line - 1)
      assert binary_part(text, first, last - first) == token
      assert message =~ reason
    end
  end

  test "native list constraint diagnostics use the failing union arm and member" do
    source = """
    spark 1
    resource SparkDiagnostics.NativeTypeConstraint.Duration do
      domain SparkDiagnostics.NativeTypeConstraint
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :examples, :union, constraints: [types: [
          earlier: [type: :duration, constraints: [signs: [:positive, :wrong]]],
          later: [type: :duration, constraints: [signs: [:positive, :wrong]]]
        ]]
      end
    end
    """

    assert [%{severity: :error, line: line, column: first, end_column: last, message: message}] =
             Diagnostics.check([{"native_list_constraint.spark", source}])

    text = source |> String.split("\n") |> Enum.at(line - 1)
    assert text =~ "later:"
    assert binary_part(text, first, last - first) == ":wrong"
    assert message =~ "expected one of"
  end

  test "native constraint diagnostics underline the constant supplying the rejected option" do
    for {attribute, token, explanation} <- [
          {"attribute :count, :integer, constraints: @bounds", "@bounds", "must be an integer"},
          {"attribute :count, :integer do\nconstraints @alias_bounds\nend", "@alias_bounds",
           "must be an integer"},
          {"attribute :counts, {:array, :integer}, constraints: [items: @bounds]", "@bounds",
           "must be an integer"},
          {"""
           attribute :event, :union, constraints: [types: [
             score: [type: :integer, constraints: @bounds],
             label: [type: :string]
           ]]
           """, "@bounds", "must be an integer"},
          {"attribute :elapsed, :duration, constraints: @sign_options", "@sign_options",
           "expected one of"},
          {"attribute :count, :integer, constraints: @unknown_options", "@unknown_options",
           "Unknown constraint 'limit'"}
        ] do
      source = """
      spark 1
      resource SparkDiagnostics.ConstantConstraints.Post do
        @minimum "ten"
        @bounds [min: @minimum, max: 20]
        @alias_bounds @bounds
        @sign_options [signs: [:positive, :wrong]]
        @unknown_options [limit: 3]
        domain SparkDiagnostics.ConstantConstraints
        storage ets
        attributes do
          uuid_primary_key :id
          #{attribute}
        end
      end
      """

      assert [%{severity: :error, line: line, column: first, end_column: last, message: message}] =
               Diagnostics.check([{"constant_constraint.spark", source}])

      text = source |> String.split("\n") |> Enum.at(line - 1)
      assert binary_part(text, first, last - first) == token
      assert message =~ explanation
    end
  end

  test "unused new types locate invalid constant-backed constraints" do
    source = """
    spark 1
    new_type SparkDiagnostics.ConstantConstraints.Count do
      @bounds [min: "ten", max: 20]
      subtype_of :integer
      constraints @bounds
    end
    """

    assert [%{severity: :error, line: 5, column: first, end_column: last, message: message}] =
             Diagnostics.check([{"constant_new_type_constraint.spark", source}])

    assert source |> String.split("\n") |> Enum.at(4) |> binary_part(first, last - first) ==
             "@bounds"

    assert message =~ "must be an integer"
  end

  test "duplicate pipeline names warn at the later declaration without requiring an action" do
    source = """
    spark 1
    resource SparkDiagnostics.DuplicatePipeline.Post do
      domain SparkDiagnostics.DuplicatePipeline
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :version, :integer
      end
      pipelines do
        pipeline :test do change increment(:version) end
        pipeline :foobar do change increment(:version) end
        pipeline :test, description: "The replacement."
      end
    end
    """

    assert [%{severity: :warning, line: 12, column: first, end_column: last, message: message}] =
             Diagnostics.check([{"duplicate_pipeline.spark", source}])

    assert source |> String.split("\n") |> Enum.at(11) |> binary_part(first, last - first) ==
             ":test"

    assert message =~ "`pipe_through :test` uses the last declaration"
  end

  test "an unattached resource fragment reports its own duplicate pipelines" do
    source = """
    spark 1
    fragment SparkDiagnostics.PipelineFragment.Shared for resource do
      pipelines do
        pipeline :test, description: "First"
        pipeline :test, description: "Second"
      end
    end
    """

    assert [%{severity: :warning, line: 5, column: first, end_column: last}] =
             Diagnostics.check([{"unattached_pipeline.spark", source}])

    assert source |> String.split("\n") |> Enum.at(4) |> binary_part(first, last - first) ==
             ":test"
  end

  test "an unresolved lookup identity is reported on the identity name" do
    source = """
    spark 1
    resource SparkDiagnostics.InterfaceIdentity.Post do
      domain SparkDiagnostics.InterfaceIdentity
      storage ets
      attributes do uuid_primary_key :id end
      actions do defaults [:read] end
      code_interface do
        define :find do
          action :read
          get_by_identity :missing
        end
      end
    end
    """

    on_exit(fn ->
      for module <- [SparkDiagnostics.InterfaceIdentity, SparkDiagnostics.InterfaceIdentity.Post] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [%{file: "identity.spark", line: 10, column: 22, end_column: 30, message: message}] =
             Diagnostics.check([{"identity.spark", source}])

    assert message =~ "refers to a non-existent identity missing"
  end

  test "interface targets that exist on only one resource point to the fragment reference" do
    path = Path.join([__DIR__, "fixtures", "shared_interfaces.spark"])
    original = File.read!(path)

    for declaration <- ["define :browse, action: :articles", "define :articles"] do
      source =
        original
        |> String.replace("SparkExamples.SharedInterface", "SparkDiagnostics.SharedInterface")
        |> String.replace(~r/define :browse[^\n]+/, declaration)

      assert [%{severity: :error, line: line, column: first, end_column: last, message: message}] =
               Diagnostics.check([{path, source}])

      assert message =~
               "SparkDiagnostics.SharedInterface.Note refers to a non-existent action articles"

      assert source |> String.split("\n") |> Enum.at(line - 1) |> binary_part(first, last - first) ==
               ":articles"
    end
  end

  test "invalid field policy selectors point to the field tokens in a shared fragment" do
    fixture = Path.join([__DIR__, "fixtures", "shared_policies.spark"])

    source =
      fixture
      |> File.read!()
      |> String.replace("SparkExamples.SharedPolicy", "SparkDiagnostics.FieldSelectors")
      |> String.replace("field_policy :secret", "field_policy [:id, :typo]")

    diagnostics = Diagnostics.check([{"field_selectors.spark", source}])
    lines = String.split(source, "\n")

    assert length(diagnostics) == 4

    assert Enum.frequencies_by(diagnostics, fn diagnostic ->
             assert diagnostic.message =~ "Invalid field reference(s) in field policy"
             assert diagnostic.file == "field_selectors.spark"
             assert diagnostic.severity == :error

             binary_part(
               Enum.at(lines, diagnostic.line - 1),
               diagnostic.column,
               diagnostic.end_column - diagnostic.column
             )
           end) == %{":id" => 2, ":typo" => 2}
  end

  test "missing field coverage points to the local or inherited field policies section" do
    path = Path.join([__DIR__, "fixtures", "shared_policies.spark"])
    original = File.read!(path)

    broken =
      original
      |> String.replace("SparkExamples.SharedPolicy", "SparkDiagnostics.FieldCoverage")
      |> String.replace("    field_policy :* do\n      authorize_if always()\n    end\n", "")

    [resources, fragments] = String.split(broken, "\nfragment ", parts: 2)

    local = """
      field_policies do
        private_fields :show
      end
    """

    resources =
      String.replace(resources, "\nend\n\nresource", "\n" <> local <> "end\n\nresource",
        global: false
      )

    sources = [
      {"consumers.spark", resources},
      {"policies.spark", "spark 1\nfragment " <> fragments}
    ]

    lines = Map.new(sources, fn {file, source} -> {file, String.split(source, "\n")} end)
    diagnostics = Diagnostics.check(sources)

    assert Enum.map(diagnostics, & &1.file) |> Enum.sort() == [
             "consumers.spark",
             "policies.spark"
           ]

    for diagnostic <- diagnostics do
      assert diagnostic.severity == :error
      assert diagnostic.message =~ "Missing field reference(s) in field policies: [:title]"

      line = lines[diagnostic.file] |> Enum.at(diagnostic.line - 1)

      assert binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column) ==
               "field_policies"
    end

    assert [] = Diagnostics.check([{"repaired.spark", original}])
  end

  test "field coverage from a compiled fragment points to the authored attachment" do
    fragment = inspect(CompiledFieldPolicies)

    source = """
    spark 1
    resource SparkDiagnostics.CompiledCoverage.Post do
      domain SparkDiagnostics.CompiledCoverage
      storage ets
      use_options fragments: [SparkDiagnostics.CompiledCoverage.Wrapper]

      attributes do
        uuid_primary_key :id
        attribute :title, :string, public?: true
        attribute :secret, :string, public?: true
      end

      actions do
        defaults [read]
      end
    end
    """

    wrapper = """
    spark 1
    fragment SparkDiagnostics.CompiledCoverage.Wrapper for resource do
      use_options fragments: [SparkDiagnostics.CompiledCoverage.Empty, #{fragment}]
    end

    fragment SparkDiagnostics.CompiledCoverage.Empty for resource do
    end
    """

    assert [%{file: "wrapper.spark", severity: :error} = error] =
             Diagnostics.check([{"resource.spark", source}, {"wrapper.spark", wrapper}])

    assert error.message =~ "Missing field reference(s) in field policies: [:title]"
    line = wrapper |> String.split("\n") |> Enum.at(error.line - 1)
    assert binary_part(line, error.column, error.end_column - error.column) == fragment

    invalid_source = String.replace(source, "attribute :secret, :string, public?: true", "")

    assert [%{file: "wrapper.spark", severity: :error} = error] =
             Diagnostics.check([{"resource.spark", invalid_source}, {"wrapper.spark", wrapper}])

    assert error.message =~ "Invalid field reference(s) in field policy: [:secret]"
    line = wrapper |> String.split("\n") |> Enum.at(error.line - 1)
    assert binary_part(line, error.column, error.end_column - error.column) == fragment

    repaired = String.replace(source, "attribute :title, :string, public?: true", "")
    assert [] = Diagnostics.check([{"resource.spark", repaired}, {"wrapper.spark", wrapper}])
  end

  test "global changes locate undefined arguments in the actions that can run them" do
    source = """
    spark 1
    resource SparkDiagnostics.GlobalChangeArguments.Post do
      domain SparkDiagnostics.GlobalChangeArguments
      storage ets

      attributes do
        uuid_primary_key :id
        attribute :points, :integer
      end

      changes do
        change atomic_set(:points, expr(arg(:delta))), where: [action_is(:insert)]
      end

      actions do
        create :insert do
          argument :delta, :integer
        end
        create :other do
          argument :other, :integer
        end
        update :edit do
          argument :typo, :integer
        end
      end
    end
    """

    assert [] = Diagnostics.check([{"global_change.spark", source}])
    invalid = String.replace(source, "arg(:delta)", "arg(:typo)")

    assert [%{file: "global_change.spark", severity: :warning} = warning] =
             Diagnostics.check([{"global_change.spark", invalid}])

    assert warning.message == "Undefined argument `typo` in action :insert."
    line = invalid |> String.split("\n") |> Enum.at(warning.line - 1)
    assert binary_part(line, warning.column, warning.end_column - warning.column) == ":typo"
  end

  test "atomic_set diagnoses related data only on the checked create path" do
    source = """
    spark 1
    resource SparkDiagnostics.AtomicInsert.Post do
      domain SparkDiagnostics.AtomicInsert
      storage ets

      attributes do
        uuid_primary_key :id
        attribute :points, :integer
      end

      relationships do
        has_many :children, SparkDiagnostics.AtomicInsert.Child
      end

      aggregates do
        count :child_count, :children
      end

      changes do
        change atomic_set(:points, expr(child_count)), where: [action_is(:update_existing)]
      end

      pipelines do
        pipeline :related do
          change atomic_set(:points, expr(children.score))
        end
      end

      actions do
        defaults [read]
        create :from_relationship do
          pipe_through :related
        end
        create :from_exists do
          change atomic_set(:points, expr(if exists(children, score > 0), do: 1, else: 0))
        end
        create :from_aggregate do
          change atomic_set(:points, expr(child_count))
        end
        create :guarded do
          change atomic_set(:points, expr(child_count)) do
            where [action_is(:update_existing)]
          end
        end
        create :from_pending_attribute do
          accept [:points]
          change atomic_set(:points, expr((atomic_ref(:points) || 0) + 1))
        end
        create :unchecked do
          change atomic_set(:points, expr(child_count), cast_atomic?: false)
        end
        update :update_existing do
          pipe_through :related
        end
      end
    end

    resource SparkDiagnostics.AtomicInsert.Child do
      domain SparkDiagnostics.AtomicInsert
      storage ets

      attributes do
        uuid_primary_key :id
        attribute :score, :integer
      end

      relationships do
        belongs_to :post, SparkDiagnostics.AtomicInsert.Post
      end

      actions do defaults [read] end
    end
    """

    lines = String.split(source, "\n")

    assert Enum.map(Diagnostics.check([{"atomic_insert.spark", source}]), fn error ->
             assert error.file == "atomic_insert.spark"
             assert error.severity == :error
             line = Enum.at(lines, error.line - 1)
             {error.message, binary_part(line, error.column, error.end_column - error.column)}
           end) == [
             {"atomic_set cannot reference related fields", "children"},
             {"atomic_set cannot use exists with relationships", "exists"},
             {"atomic_set cannot reference related aggregates", "child_count"}
           ]
  end

  test "expression diagnostics locate native and registered action behavior options" do
    source = """
    spark 1
    resource SparkDiagnostics.StepExpression.Post do
      domain SparkDiagnostics.StepExpression
      storage ets
      use_options fragments: [SparkDiagnostics.StepExpression.Shared]
      attributes do
        uuid_primary_key :id
        attribute :points, :integer
      end
      actions do
        defaults [:read]
        read :recent do
          prepare build(filter: expr(unknown_prepare(points)))
        end
        action :preview, :integer do
          run run_expression(expr(unknown_generic(1)))
        end
        update :score do
          require_atomic? false
          argument :amount, :integer
          change atomic_update(:points, expr(unknown_atomic(points, arg(:amount))))
          change filter(expr(unknown_filter(points))) do
            where check_expression(expr(unknown_guard(points)))
          end
          validate check_expression(expr(unknown_validation(points)))
          pipe_through [:review]
        end
      end
    end
    """

    fragment = """
    spark 1
    fragment SparkDiagnostics.StepExpression.Shared for resource do
      pipelines do
        pipeline :review do
          validate check_expression(expr(unknown_fragment(points)))
        end
      end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.StepExpression.Post,
            SparkDiagnostics.StepExpression.Shared,
            SparkDiagnostics.StepExpression
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    options = [
      behaviors: [
        validation: [
          check_expression: [
            implementation: CheckExpression,
            arguments: [expression: [type: :any, required: true]]
          ]
        ],
        action_implementation: [
          run_expression: [
            implementation: RunExpression,
            arguments: [expression: [type: :any, required: true]]
          ]
        ]
      ]
    ]

    sources = %{"steps.spark" => source, "review.spark" => fragment}
    diagnostics = Diagnostics.check(Enum.to_list(sources), options)

    assert length(diagnostics) == 7

    assert Enum.sort(
             for diagnostic <- diagnostics do
               assert diagnostic.severity == :error

               line =
                 sources[diagnostic.file] |> String.split("\n") |> Enum.at(diagnostic.line - 1)

               name =
                 binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)

               assert diagnostic.message =~
                        "No such function #{name} for resource SparkDiagnostics.StepExpression.Post"

               {diagnostic.file, name}
             end
           ) == [
             {"review.spark", "unknown_fragment"},
             {"steps.spark", "unknown_atomic"},
             {"steps.spark", "unknown_filter"},
             {"steps.spark", "unknown_generic"},
             {"steps.spark", "unknown_guard"},
             {"steps.spark", "unknown_prepare"},
             {"steps.spark", "unknown_validation"}
           ]
  end

  test "presence validations underline unknown fields using the compiled action scope" do
    source = """
    spark 1
    resource SparkDiagnostics.Presence.Post do
      domain SparkDiagnostics.Presence
      storage ets
      @typo :constnt
      attributes do
        uuid_primary_key :id
        attribute :title, :string
        timestamps()
      end
      pipelines do
        pipeline :publishing do
          validate present([:approval, :titel, :inserted_at])
        end
      end
      validations do
        validate absent(:approvla), where: action_is(:publish)
      end
      actions do
        create :publish do
          argument :approval, :string
          pipe_through :publishing
          validate attributes_present(:approval)
          validate present(@typo)
        end
        create :draft do
        end
        read :find do
          argument :term, :string
          validate Ash.Resource.Validation.Builtins.present([:term, :temr])
        end
      end
    end
    """

    lines = String.split(source, "\n")
    diagnostics = Diagnostics.check([{"presence.spark", source}])

    spans =
      for diagnostic <- diagnostics do
        assert %{
                 file: "presence.spark",
                 severity: :warning,
                 line: line,
                 column: first,
                 end_column: last
               } =
                 diagnostic

        token = lines |> Enum.at(line - 1) |> binary_part(first, last - first)
        {token, diagnostic.message}
      end

    assert Enum.sort(spans) ==
             Enum.sort([
               {":titel", "Unknown attribute or argument :titel in action :publish."},
               {":approvla", "Unknown attribute or argument :approvla in action :publish."},
               {":approval", "Unknown attribute :approval in action :publish."},
               {"@typo", "Unknown attribute or argument :constnt in action :publish."},
               {":temr", "Unknown argument :temr in action :find."}
             ])
  end

  test "resource-wide validation warnings use the destroy scope of soft destroys" do
    source = """
    spark 1
    resource SparkDiagnostics.SoftDestroy.Post do
      domain SparkDiagnostics.SoftDestroy
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :archived, :boolean
      end
      validations do
        validate present(:archival_reason), on: :destroy
        validate present(:archvial_reason), on: :destroy
        validate present(:update_only), on: :update, where: action_is(:archive)
      end
      actions do
        defaults [:read]
        destroy :archive do
          soft? true
          require_atomic? false
          argument :archival_reason, :string
          change set_attribute(:archived, true)
        end
      end
    end
    """

    assert [
             %{
               file: "soft_destroy.spark",
               severity: :warning,
               line: line,
               column: first,
               end_column: last,
               message: "Unknown attribute or argument :archvial_reason in action :archive."
             }
           ] = Diagnostics.check([{"soft_destroy.spark", source}])

    assert source |> String.split("\n") |> Enum.at(line - 1) |> binary_part(first, last - first) ==
             ":archvial_reason"

    corrected = String.replace(source, ":archvial_reason", ":archival_reason")
    assert Diagnostics.check([{"soft_destroy.spark", corrected}]) == []
    Ash.SparkFile.compile!([{"soft_destroy.spark", corrected}])

    post = struct(SparkDiagnostics.SoftDestroy.Post, id: Ash.UUID.generate())
    assert %{valid?: false} = Ash.Changeset.for_destroy(post, :archive)

    assert %{valid?: true, action_type: :destroy} =
             Ash.Changeset.for_destroy(post, :archive, %{archival_reason: "Expired"})
  end

  test "nested presence checks and where guards use their source range and calling action" do
    source = """
    spark 1
    resource SparkDiagnostics.NestedPresence.Post do
      domain SparkDiagnostics.NestedPresence
      storage ets
      @unknown :unknown_title
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      pipelines do
        pipeline :review do
          validate all([present(:title), negate(absent(:reasno))]) do
            where attributes_present([:title, @unknown])
          end
        end
      end
      preparations do
        prepare build(limit: 1), where: absent(:searhc)
      end
      actions do
        create :publish do
          argument :reason, :string
          pipe_through :review, where: present(:approvla)
          change set_attribute(:title, "Published"), where: present([:reason, :chang_typo])
          validate absent(:title), where: any([absent(:reason), present(:guard_typo)])
        end
        create :draft do
          argument :approvla, :string
          argument :reasno, :string
        end
        read :search do
          argument :search, :string
        end
      end
    end
    """

    lines = String.split(source, "\n")

    spans =
      for diagnostic <- Diagnostics.check([{"nested_presence.spark", source}]) do
        assert %{
                 file: "nested_presence.spark",
                 severity: :warning,
                 line: line,
                 column: first,
                 end_column: last
               } = diagnostic

        token = lines |> Enum.at(line - 1) |> binary_part(first, last - first)
        {token, diagnostic.message}
      end

    assert Enum.sort(spans) ==
             Enum.sort([
               {":reasno", "Unknown attribute or argument :reasno in action :publish."},
               {"@unknown", "Unknown attribute :unknown_title in action :publish."},
               {":searhc", "Unknown argument :searhc in action :search."},
               {":approvla", "Unknown attribute or argument :approvla in action :publish."},
               {":chang_typo", "Unknown attribute or argument :chang_typo in action :publish."},
               {":guard_typo", "Unknown attribute or argument :guard_typo in action :publish."}
             ])
  end

  test "built-in validation warnings distinguish fields, relationships, and literal options" do
    source = """
    spark 1
    resource SparkDiagnostics.ValidationOperands.Post do
      domain SparkDiagnostics.ValidationOperands
      storage ets
      @typo :confirmaton
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      relationships do
        belongs_to :owner, __MODULE__
      end
      actions do
        create :publish do
          argument :confirmation, :string
          validate confirm(:title, :confirmation)
          validate confirm(:titel, @typo)
          validate string_length(:titl, min: 2)
          validate one_of(:title, [:literal, :values])
          validate one_of(:missing, [:another_literal])
          validate changing(:owner)
          validate changing(:onwer)
        end
        read :search do
          argument :term, :string
          validate all([byte_size(:temr, min: 1), match(:title, regex("^[A-Z]"))])
          validate match(:term, regex("^[A-Z]"))
        end
      end
    end
    """

    lines = String.split(source, "\n")

    spans =
      for diagnostic <- Diagnostics.check([{"validation_operands.spark", source}]) do
        assert %{
                 file: "validation_operands.spark",
                 severity: :warning,
                 line: line,
                 column: first,
                 end_column: last
               } =
                 diagnostic

        token = lines |> Enum.at(line - 1) |> binary_part(first, last - first)
        {token, diagnostic.message}
      end

    assert Enum.sort(spans) ==
             Enum.sort([
               {":titel", "Unknown attribute or argument :titel in action :publish."},
               {"@typo", "Unknown attribute or argument :confirmaton in action :publish."},
               {":titl", "Unknown attribute or argument :titl in action :publish."},
               {":missing", "Unknown attribute or argument :missing in action :publish."},
               {":onwer", "Unknown attribute or relationship :onwer in action :publish."},
               {":temr", "Unknown argument :temr in action :search."},
               {":title", "Unknown argument :title in action :search."}
             ])
  end

  test "comparison warnings use runtime action inputs and point at each authored operand" do
    source = """
    spark 1
    resource SparkDiagnostics.ComparisonOperands.Post do
      domain SparkDiagnostics.ComparisonOperands
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :points, :integer
        attribute :ceiling, :integer
        attribute :floor, :integer
      end
      validations do
        validate numericality(:minimum, less_than: {:ref, :ceiling}), on: :read
      end
      pipelines do
        pipeline :checks do
          validate all([compare(:minimum, [greater_than: {:ref, :floor}]), compare(:points, is_nil: false)])
        end
      end
      actions do
        read :search do
          argument :minimum, :integer
          argument :ceiling, :integer
          argument :points, :integer
          argument :floor, :integer
          pipe_through :checks
        end
        read :browse do
          argument :minimum, :integer
          pipe_through :checks
          validate compare(:points, greater_than: :floor)
        end
        create :publish do
          argument :minimum, :integer
          pipe_through :checks
        end
      end
    end
    """

    assert comparison_diagnostics(source) == [
             {12, ":ceiling", "Unknown argument :ceiling in action :browse."},
             {16, ":floor", "Unknown argument :floor in action :browse."},
             {16, ":points", "Unknown argument :points in action :browse."},
             {30, ":points", "Unknown argument :points in action :browse."},
             {30, ":floor", "Unknown argument :floor in action :browse."}
           ]

    guarded =
      String.replace(source, "on: :read", "on: :read, where: action_is(:search)")
      |> String.replace(
        "argument :minimum, :integer\n      pipe_through :checks\n      validate compare(:points, greater_than: :floor)",
        "argument :minimum, :integer\n      pipe_through :checks, where: action_is(:search)\n      validate compare(:minimum, greater_than: {:value, :floor})"
      )

    assert comparison_diagnostics(guarded) == []
  end

  defp comparison_diagnostics(source) do
    lines = String.split(source, "\n")

    diagnostics = Diagnostics.check([{"comparison_operands.spark", source}])
    assert Enum.all?(diagnostics, &(&1.severity == :warning))

    for %{file: "comparison_operands.spark"} = warning <-
          Enum.sort_by(diagnostics, &{&1.line, &1.column}) do
      token =
        lines
        |> Enum.at(warning.line - 1)
        |> binary_part(warning.column, warning.end_column - warning.column)

      {warning.line, token, warning.message}
    end
  end

  test "argument-only validation warnings identify each caller missing the authored argument" do
    source = """
    spark 1
    resource SparkDiagnostics.SharedArguments.Post do
      domain SparkDiagnostics.SharedArguments
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :status, :string
      end
      validations do
        validate argument_equals(:status, :status), on: :read
      end
      preparations do
        prepare build(limit: 1), where: argument_in(:status, [:draft, :status])
      end
      actions do
        read :search do argument :status, :string end
        read :browse
      end
    end
    """

    lines = String.split(source, "\n")
    diagnostics = Diagnostics.check([{"shared_arguments.spark", source}])

    assert length(diagnostics) == 2

    for warning <- diagnostics do
      assert warning.severity == :warning
      assert warning.message == "Unknown argument :status in action :browse."
      line = Enum.at(lines, warning.line - 1)
      assert {warning.column, 7} == :binary.match(line, ":status")
      assert warning.end_column == warning.column + 7
    end

    corrected =
      source
      |> String.replace(", on: :read", ", on: :read, where: action_is(:search)")
      |> String.replace(
        "where: argument_in(:status, [:draft, :status])",
        "where: [action_is(:search), argument_in(:status, [:draft, :status])]"
      )

    assert Diagnostics.check([{"shared_arguments.spark", corrected}]) == []
  end

  test "validation guard diagnostics respect the order Ash evaluates conditions" do
    source = """
    spark 1
    resource SparkDiagnostics.GuardOrder.Post do
      domain SparkDiagnostics.GuardOrder
      storage ets
      attributes do
        uuid_primary_key :id
      end
      preparations do
        prepare build(limit: 1), where: [present(:before_global), action_is(:search), present(:after_global)]
      end
      pipelines do
        pipeline :checks do
          validate present(:body), where: [present(:before_pipeline), action_is(:search), present(:after_pipeline)]
        end
      end
      actions do
        read :search do
          argument :after_global, :string
          argument :after_pipeline, :string
          argument :body, :string
          pipe_through :checks
        end
        read :browse do
          validate present(:local_body), where: [present(:before_local), action_is(:search), present(:after_local)]
          pipe_through :checks, where: [present(:before_invocation), action_is(:browse)]
        end
        read :skip do
          pipe_through :checks, where: [action_is(:browse), present(:after_invocation)]
        end
      end
    end
    """

    lines = String.split(source, "\n")
    diagnostics = Diagnostics.check([{"guard_order.spark", source}])

    assert Enum.sort(
             for %{severity: :warning} = warning <- diagnostics do
               token =
                 lines
                 |> Enum.at(warning.line - 1)
                 |> binary_part(warning.column, warning.end_column - warning.column)

               {token, warning.message}
             end
           ) ==
             Enum.sort([
               {":before_global",
                "Unknown argument :before_global in actions :browse, :search, :skip."},
               {":before_pipeline",
                "Unknown argument :before_pipeline in actions :browse, :search."},
               {":before_local", "Unknown argument :before_local in action :browse."},
               {":before_invocation", "Unknown argument :before_invocation in action :browse."}
             ])
  end

  test "native pipeline argument validation follows each caller" do
    source = """
    spark 1
    resource SparkDiagnostics.PipelineInputs.Post do
      domain SparkDiagnostics.PipelineInputs
      storage ets

      attributes do uuid_primary_key :id end

      pipelines do
        pipeline :require_reason do
          validate argument_equals(:reason, "reviewed")
        end
      end

      actions do
        defaults [:read]
        update :publish do
          argument :reason, :string
          pipe_through :require_reason
        end
        update :revise do
          argument :reason, :string
          pipe_through [:require_reason]
        end
        update :unrelated do end
      end
    end
    """

    assert [] = Diagnostics.check([{"pipeline_inputs.spark", source}])

    resource = SparkDiagnostics.PipelineInputs.Post
    post = Ash.Seed.seed!(resource, %{})
    assert {:ok, _post} = Ash.update(post, %{reason: "reviewed"}, action: :publish)
    assert {:error, %Ash.Error.Invalid{}} = Ash.update(post, %{reason: "draft"}, action: :publish)

    missing =
      String.replace(
        source,
        "argument :reason, :string\n      pipe_through [:require_reason]",
        "pipe_through [:require_reason]"
      )

    assert [%{severity: :warning, message: message, line: line, column: column, end_column: last}] =
             Diagnostics.check([{"pipeline_inputs.spark", missing}])

    assert message =~ "revise"
    assert message =~ ":reason"

    assert binary_part(Enum.at(String.split(missing, "\n"), line - 1), column, last - column) ==
             ":reason"
  end

  test "pipe_through guards and pipeline guards keep distinct source ranges" do
    source = """
    spark 1
    resource SparkDiagnostics.PipelineOrigin.Post do
      domain SparkDiagnostics.PipelineOrigin
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :points, :integer
      end
      pipelines do
        pipeline :review do
          change increment(:points), where: check_expression(expr(unknown_guard(points)))
        end
      end
      actions do
        defaults [:read]
        update :score do
          require_atomic? false
          pipe_through [:review], where: check_expression(expr(unknown_guard(points)))
          pipe_through [:review] do
            where check_expression(expr(unknown_block_guard(points)))
          end
        end
      end
    end
    """

    on_exit(fn ->
      for module <- [SparkDiagnostics.PipelineOrigin, SparkDiagnostics.PipelineOrigin.Post] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    options = [
      behaviors: [
        validation: [
          check_expression: [
            implementation: CheckExpression,
            arguments: [expression: [type: :any, required: true]]
          ]
        ]
      ]
    ]

    lines = String.split(source, "\n")
    diagnostics = Diagnostics.check([{"pipe_through.spark", source}], options)

    assert Enum.sort(
             for diagnostic <- diagnostics do
               assert diagnostic.file == "pipe_through.spark"
               assert diagnostic.severity == :error
               line = Enum.at(lines, diagnostic.line - 1)

               call =
                 binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)

               assert diagnostic.message =~ "No such function #{call}"
               {diagnostic.line, call}
             end
           ) == [{11, "unknown_guard"}, {18, "unknown_guard"}, {20, "unknown_block_guard"}]
  end

  test "a missing pipeline points to its name inside a list" do
    source = """
    spark 1
    resource SparkDiagnostics.MissingPipeline.Post do
      domain SparkDiagnostics.MissingPipeline
      storage ets
      attributes do uuid_primary_key :id end
      actions do
        defaults [:read]
        update :score do
          pipe_through [:missing]
        end
      end
    end
    """

    for options <- [[], [sections: %{{:resource, "custom"} => {__MODULE__, :unused}}]] do
      assert [
               %{
                 file: "missing_pipeline.spark",
                 line: 9,
                 column: 20,
                 end_column: 28,
                 severity: :error,
                 message: message
               }
             ] = Diagnostics.check([{"missing_pipeline.spark", source}], options)

      assert message =~ "no pipeline named `missing` exists"
    end
  end

  test "missing pipelines in shared actions identify the resources and underline each reference" do
    fragment = """
    spark 1
    fragment SparkDiagnostics.SharedPipeline.Actions for resource do
      @second :second
      @steps [:first, :second]
      actions do
        create :write do
          pipe_through REFERENCES
        end
      end
    end
    """

    host = fn module, pipeline ->
      """
      spark 1
      resource SparkDiagnostics.SharedPipeline.#{module} do
        domain SparkDiagnostics.SharedPipeline
        storage ets
        use_options fragments: [SparkDiagnostics.SharedPipeline.Actions]
        attributes do uuid_primary_key :id end
        pipelines do
          pipeline #{pipeline}
        end
      end
      """
    end

    resources = [
      {"has_first.spark", host.("HasFirst", ":first")},
      {"has_second.spark", host.("HasSecond", ":second")}
    ]

    for {reference, first_token, second_token} <- [
          {"[:first, :second]", ":first", ":second"},
          {"[:first, @second]", ":first", "@second"},
          {"@steps", "@steps", "@steps"}
        ],
        options <- [[], [sections: %{{:resource, "custom"} => {__MODULE__, :unused}}]] do
      source = String.replace(fragment, "REFERENCES", reference)
      diagnostics = Diagnostics.check([{"shared_actions.spark", source} | resources], options)
      assert length(diagnostics) == 2

      for {missing, resource, token} <- [
            {"first", "HasSecond", first_token},
            {"second", "HasFirst", second_token}
          ] do
        diagnostic =
          Enum.find(diagnostics, &(&1.message =~ "no pipeline named `#{missing}` exists"))

        assert %{
                 severity: :error,
                 file: "shared_actions.spark",
                 line: 7,
                 column: first,
                 end_column: last
               } = diagnostic

        assert diagnostic.message =~ "SparkDiagnostics.SharedPipeline.#{resource}"

        text = source |> String.split("\n") |> Enum.at(6)
        assert binary_part(text, first, last - first) == token
      end
    end
  end

  test "native identity verification reports each invalid key at its source" do
    source = """
    spark 1
    resource SparkDiagnostics.IdentityKeys.Post do
      domain SparkDiagnostics.IdentityKeys
      storage ets

      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end

      actions do defaults [:read] end

      identities do
        identity :by_title, [
          :title,
          :missing,
          :other
        ] do
          pre_check? true
        end
        identity :by_name, :unknown, pre_check?: true
      end
    end
    """

    diagnostics = Diagnostics.check([{"identity_keys.spark", source}])

    assert Enum.map(diagnostics, fn diagnostic ->
             %{line: line, column: first, end_column: last, severity: :warning} = diagnostic
             text = Enum.at(String.split(source, "\n"), line - 1)
             binary_part(text, first, last - first)
           end) == [":missing", ":other", ":unknown"]
  end

  test "unknown pipeline and increment targets are both reported on their atoms" do
    source = """
    spark 1
    resource SparkDiagnostics.PipelineTypos.Post do
      domain SparkDiagnostics.PipelineTypos
      storage mnesia

      pipelines do
        pipeline :test do
          change increment(:versison)
        end
      end

      actions do
        defaults [read, create, destroy]

        create :test do
          pipe_through :foobar
        end
      end

      attributes do
        uuid_primary_key :id

        attribute :version, :integer do
          default 0
        end

        timestamps()
      end

      policies do
        policy action(read) do
          authorize_if actor_present()
        end
      end
    end
    """

    diagnostics = Diagnostics.check([{"pipeline_typos.spark", source}])
    lines = String.split(source, "\n")

    assert Enum.map(diagnostics, fn diagnostic ->
             assert diagnostic.file == "pipeline_typos.spark"
             assert diagnostic.severity == :error
             line = Enum.at(lines, diagnostic.line - 1)
             binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)
           end) == [":versison", ":foobar"]

    assert [attribute, pipeline] = diagnostics
    assert attribute.message =~ "Unknown attribute :versison"
    assert pipeline.message =~ "no pipeline named `foobar` exists"
  end

  test "increment rejects strings and timestamps inside an unused pipeline" do
    source = """
    spark 1
    resource SparkDiagnostics.IncrementTypes.Post do
      domain SparkDiagnostics.IncrementTypes
      storage mnesia
      pipelines do
        pipeline :count do
          change increment(:version)
        end
        pipeline :unused do
          change increment(:name)
          change increment(:inserted_at)
        end
      end
      actions do
        defaults [read]
        update :count do
          pipe_through :count
        end
      end
      attributes do
        uuid_primary_key :id
        attribute :name, :string
        timestamps()
        attribute :version, :integer, default: 0
      end
    end
    """

    diagnostics = Diagnostics.check([{"increment_types.spark", source}])

    assert Enum.map(diagnostics, fn diagnostic ->
             %{line: line, column: first, end_column: last, severity: :error} = diagnostic
             text = Enum.at(String.split(source, "\n"), line - 1)
             binary_part(text, first, last - first)
           end) == [":name", ":inserted_at"]

    assert Enum.map(diagnostics, & &1.message) == [
             "increment cannot add to attribute :name of type :string.",
             "increment cannot add to attribute :inserted_at of type :utc_datetime_usec."
           ]
  end

  test "increment checks compiled attribute types when a resource activates an extension" do
    source = """
    spark 1
    resource SparkDiagnostics.ExtensionIncrement.Post do
      domain SparkDiagnostics.ExtensionIncrement
      storage ets
      catalog_keys do
        enabled? true
      end
      pipelines do
        pipeline :count do
          change increment(:version)
        end
        pipeline :unused do
          change increment(:catalog_label)
          change increment(:inserted_at)
        end
      end
      actions do
        defaults [read]
        update :count do
          pipe_through :count
        end
      end
      attributes do
        uuid_primary_key :id
        catalog_key :catalog_label, :string
        catalog_key :version, :integer, default: 0
        timestamps()
      end
    end
    """

    diagnostics =
      Diagnostics.check([{"extension_increment.spark", source}],
        extensions: [resource: [CatalogPatch]]
      )

    assert Enum.map(diagnostics, fn diagnostic ->
             %{line: line, column: first, end_column: last, severity: :error} = diagnostic
             text = Enum.at(String.split(source, "\n"), line - 1)
             {binary_part(text, first, last - first), diagnostic.message}
           end) == [
             {":catalog_label",
              "increment cannot add to attribute :catalog_label of type :string."},
             {":inserted_at",
              "increment cannot add to attribute :inserted_at of type :utc_datetime_usec."}
           ]
  end

  test "attribute change helpers check the active extension's compiled attributes" do
    source = """
    spark 1
    resource SparkDiagnostics.ChangeTargets.Post do
      domain SparkDiagnostics.ChangeTargets
      storage ets
      catalog_keys do
        enabled? true
      end

      attributes do
        uuid_primary_key :id
        catalog_key :label, :string
        catalog_key :version, :integer, default: 0
      end

      pipelines do
        pipeline :unused do
          change set_attribute(:label, "valid")
          change optimistic_lock(:version)
          change set_attribute(:set_missing, "oops")
          change set_new_attribute(:new_missing, "oops")
          change Ash.Resource.Change.Builtins.atomic_set(:insert_missing, expr(1))
          change atomic_update(:update_missing, expr(arg(:delta)))
          change atomic_update(implementation(target), expr(arg(:delta)))
          change optimistic_lock(:label)
          change prevent_change(:prevent_missing)
          change update_change(:callback_missing, implementation(trim))
        end
      end

      actions do
        defaults [:read, create: []]
      end
    end
    """

    diagnostics =
      Diagnostics.check([{"change_targets.spark", source}],
        extensions: [resource: [CatalogPatch]],
        bindings: %{"trim" => &String.trim/1, "target" => :bound_missing}
      )

    assert Enum.map(diagnostics, fn diagnostic ->
             assert diagnostic.severity == :error
             text = Enum.at(String.split(source, "\n"), diagnostic.line - 1)
             binary_part(text, diagnostic.column, diagnostic.end_column - diagnostic.column)
           end) == [
             ":set_missing",
             ":new_missing",
             ":insert_missing",
             ":update_missing",
             "implementation(target)",
             ":label",
             ":prevent_missing",
             ":callback_missing"
           ]

    assert Enum.map(diagnostics, & &1.message) == [
             "Unknown attribute :set_missing in set_attribute.",
             "Unknown attribute :new_missing in set_new_attribute.",
             "Unknown attribute :insert_missing in atomic_set.",
             "Unknown attribute :update_missing in atomic_update.",
             "Unknown attribute :bound_missing in atomic_update.",
             "optimistic_lock cannot add to attribute :label of type :string.",
             "Unknown attribute :prevent_missing in prevent_change.",
             "Unknown attribute :callback_missing in update_change."
           ]
  end

  test "increment reports invalid option names and literals at their tokens" do
    source = """
    spark 1
    resource SparkDiagnostics.IncrementOptions.Counter do
      domain SparkDiagnostics.IncrementOptions
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :version, :integer, default: 0
      end
      pipelines do
        pipeline :unused do
          change increment(:version, amuont: 2, overflow_limit: "never")
          change Ash.Resource.Change.Builtins.increment(:version, [amount: :many])
        end
      end
    end
    """

    diagnostics = Diagnostics.check([{"increment_options.spark", source}])

    assert Enum.map(diagnostics, fn diagnostic ->
             %{line: line, column: first, end_column: last, severity: :error} = diagnostic
             text = Enum.at(String.split(source, "\n"), line - 1)
             binary_part(text, first, last - first)
           end) == ["amuont", ~s("never"), ":many"]

    assert [%{message: unknown}, %{message: invalid_limit}, %{message: invalid_amount}] =
             diagnostics

    assert unknown == "increment: unknown option :amuont"
    assert invalid_limit =~ "overflow_limit"
    assert invalid_amount =~ "amount"

    assert_raise CompileError, ~r/increment: unknown option :amuont/, fn ->
      Ash.SparkFile.compile!([{"increment_options.spark", source}])
    end
  end

  def pass_changeset(changeset, _context), do: changeset

  test "schema-backed helpers locate invalid options in their behavior positions" do
    source = """
    spark 1
    resource SparkDiagnostics.HelperOptions.Counter do
      domain SparkDiagnostics.HelperOptions
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :version, :integer, default: 0
      end
      actions do
        update :bump do
          require_atomic? false
          change get_and_lock_for_update(skip_atomc?: true)
          change atomic_update(:version, expr(version + 1), cast_atomic?: :sometimes)
          change before_action(implementation(hook), prepend?: 1)
          validate negate(present(:version, at_least: "one"))
        end
      end
    end
    """

    diagnostics =
      Diagnostics.check([{"helper_options.spark", source}],
        bindings: %{"hook" => &__MODULE__.pass_changeset/2}
      )

    assert Enum.map(diagnostics, fn diagnostic ->
             %{line: line, column: first, end_column: last, severity: :error} = diagnostic
             text = Enum.at(String.split(source, "\n"), line - 1)
             binary_part(text, first, last - first)
           end) == ["skip_atomc?", ":sometimes", "1", ~s("one")]
  end

  test "build highlights unknown options, invalid literals and missing selected attributes" do
    source = """
    spark 1
    resource SparkDiagnostics.PreparedQuery.Post do
      domain SparkDiagnostics.PreparedQuery
      storage ets
      attributes do uuid_primary_key :id end
      actions do
        read :list do
          prepare build(limt: 2, offset: "none", select: [:missing])
        end
      end
    end
    """

    check = fn source ->
      Enum.map(Diagnostics.check([{"prepare_query.spark", source}]), fn
        %{line: line, column: first, end_column: last, severity: :error, message: message} ->
          text = Enum.at(String.split(source, "\n"), line - 1)
          {binary_part(text, first, last - first), message}
      end)
    end

    assert [{"limt", "build: unknown option :limt"}, {~s("none"), offset}] = check.(source)
    assert offset =~ "offset"

    source = source |> String.replace("limt", "limit") |> String.replace(~s("none"), "nil")
    assert [{":missing", missing}] = check.(source)
    assert missing =~ "missing"

    assert [] = check.(String.replace(source, ":missing", ":id"))
  end

  test "aggregate pagination errors point at the nested query options" do
    path = Path.join(__DIR__, "fixtures/prepared_aggregate.spark")
    source = File.read!(path)

    invalid =
      source
      |> String.replace(
        "  relationships do",
        """
          calculations do
            calculate :total, :integer, expr(count(children, [query: ["limit": 1]]))
          end

          relationships do
        """
        |> String.trim_trailing(),
        global: false
      )
      |> String.replace(
        "query: [filter: expr(label ==",
        "query: [offset: 1, filter: expr(label ==",
        global: false
      )
      |> String.replace(
        "    read :ranked do",
        "    read :ranked do\n      prepare build(limit: 1)"
      )

    diagnostics = Diagnostics.check([{path, invalid}])

    assert Enum.map(diagnostics, fn diagnostic ->
             %{line: line, column: first, end_column: last, severity: :error} = diagnostic
             text = Enum.at(String.split(invalid, "\n"), line - 1)
             {binary_part(text, first, last - first), diagnostic.message}
           end) == [
             {~s("limit"), "Cannot set limit on aggregate query"},
             {"offset", "Cannot set offset on aggregate query"}
           ]

    assert_raise CompileError, ~r/Cannot set limit on aggregate query/, fn ->
      Ash.SparkFile.compile!([{path, invalid}])
    end

    valid =
      invalid
      |> String.replace(~s(query: ["limit": 1]), "query: [limit: nil]")
      |> String.replace("query: [offset: 1,", "query: [offset: 0,")
      |> String.replace(
        "SparkExamples.PreparedAggregate",
        "SparkExamples.UnpagedPreparedAggregate"
      )

    assert [] == Diagnostics.check([{path, valid}])

    exists_filter =
      String.replace(
        valid,
        "count(children, [query: [limit: nil]])",
        "exists(children, [query: [limit: 1]])"
      )

    assert Ash.SparkFile.compile!([{path, exists_filter}]) =~ "exists(children"
  end

  test "unrelated aggregates identify unavailable targets in declarations and expressions" do
    source = """
    spark 1
    alias SparkDiagnostics.AggregateTarget.Unavailable, as: Missing
    alias SparkDiagnostics.AggregateTarget.Child, as: Child

    resource SparkDiagnostics.AggregateTarget.Post do
      domain SparkDiagnostics.AggregateTarget
      storage ets
      ets do private? true end
      attributes do uuid_primary_key :id end
      actions do
        defaults [:read, :create]
        read :invalid do
          filter expr(count(Missing) > 0)
        end
        read :invalid_relative do
          filter expr(count(__MODULE__.Unknown) > 0)
        end
        read :valid do
          filter expr(count(Child) > 0)
        end
      end
      aggregates do
        count :missing, Missing
        count :wrong_kind, String
        count :valid_count, Child
      end
    end

    resource SparkDiagnostics.AggregateTarget.Child do
      domain SparkDiagnostics.AggregateTarget
      storage ets
      ets do private? true end
      attributes do uuid_primary_key :id end
      actions do defaults [:read, :create] end
    end
    """

    post = SparkDiagnostics.AggregateTarget.Post
    child = SparkDiagnostics.AggregateTarget.Child

    on_exit(fn ->
      for module <- [post, child, SparkDiagnostics.AggregateTarget] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    {diagnostics, _output} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Diagnostics.check([{"aggregate_targets.spark", source}])
      end)

    assert Enum.map(Enum.sort_by(diagnostics, & &1.line), fn diagnostic ->
             assert diagnostic.message =~ "No such resource"
             line = Enum.at(String.split(source, "\n"), diagnostic.line - 1)

             token =
               binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)

             {diagnostic.severity, token}
           end) == [
             {:error, "Missing"},
             {:error, "__MODULE__.Unknown"},
             {:warning, "Missing"},
             {:warning, "String"}
           ]

    assert {:error, %Ash.Error.Invalid{} = error} = Ash.read(post, action: :invalid)

    assert Exception.message(error) =~
             "No such resource SparkDiagnostics.AggregateTarget.Unavailable"

    assert {:error, %Ash.Error.Invalid.NoSuchResource{resource: String}} =
             Ash.Query.Aggregate.new(post, :wrong_kind, :count, resource: String)

    record = Ash.create!(post, %{})
    Ash.create!(child, %{})
    assert [%{id: id}] = Ash.read!(post, action: :valid)
    assert id == record.id
    assert %{valid_count: 1} = Ash.load!(record, :valid_count)
  end

  test "aggregate pagination errors locate nested interface defaults in resources and domains" do
    source =
      __DIR__
      |> Path.join("fixtures/prepared_aggregate.spark")
      |> File.read!()
      |> String.replace("SparkExamples.PreparedAggregate", "SparkDiagnostics.AggregatePagination")
      |> String.replace(
        "  actions do",
        """
          code_interface do
            define :index do
              action :read
              default_options [query: [
                limit: 3,
                aggregate: {:matches, :count, :children, [query: ["limit": 1, offset: 2]]},
                aggregate: {:other_matches, :count, :children, [query: [offset: 3]]},
                aggregate: {:with_parent, :count, :children, [query: [
                  aggregate: {:related_count, :count, :parent, [query: [limit: 2]]}
                ]]}
              ]]
            end
          end
          actions do
        """
        |> String.trim_trailing(),
        global: false
      )
      |> Kernel.<>("""

      domain SparkDiagnostics.AggregatePagination do
        resources do
          resource SparkDiagnostics.AggregatePagination.Parent do
            define :index, action: :read, default_options: [
              query: [aggregate: {:matches, :count, :children, [query: [limit: 4]]}]
            ]
          end
          resource SparkDiagnostics.AggregatePagination.Child
        end
      end
      """)

    lines = String.split(source, "\n")
    diagnostics = Diagnostics.check([{"interface_aggregate_pagination.spark", source}])

    assert Enum.map(diagnostics, fn
             %{severity: :error, message: message, line: line, column: first, end_column: last} ->
               {binary_part(Enum.at(lines, line - 1), first, last - first), message}
           end) ==
             [
               {~s("limit"), "Cannot set limit on aggregate query"},
               {"offset", "Cannot set offset on aggregate query"},
               {"offset", "Cannot set offset on aggregate query"},
               {"limit", "Cannot set limit on aggregate query"},
               {"limit", "Cannot set limit on aggregate query"}
             ]

    assert_raise CompileError, ~r/Cannot set limit on aggregate query/, fn ->
      Ash.SparkFile.compile!([{"interface_aggregate_pagination.spark", source}])
    end

    valid =
      source
      |> String.replace(~s("limit": 1), "limit: nil")
      |> String.replace("offset: 2", "offset: 0")
      |> String.replace("offset: 3", "offset: nil")
      |> String.replace("limit: 2", "limit: nil")
      |> String.replace("limit: 4", "limit: nil")

    assert [] = Diagnostics.check([{"interface_aggregate_pagination.spark", valid}])
  end

  test "native managed relationship warnings point to the originating pipeline arguments and options" do
    resource = """
    spark 1
    resource SparkDiagnostics.ManagedRelationships.Post do
      domain SparkDiagnostics.ManagedRelationships
      storage ets
      use_options fragments: [SparkDiagnostics.ManagedRelationships.Steps]
      attributes do uuid_primary_key :id end
      relationships do
        has_many :replies, SparkDiagnostics.ManagedRelationships.Post
      end
      actions do
        defaults [:read]
        create :publish do
          argument :replies, {:array, :map}
          pipe_through :manage
        end
      end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.ManagedRelationships,
            SparkDiagnostics.ManagedRelationships.Post,
            SparkDiagnostics.ManagedRelationships.Steps
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    for {arguments, token, message} <- [
          {":other, :replies, type: :create", ":other", "has no argument `:other`"},
          {":replies, :unknown, type: :create", ":unknown", "No such relationship unknown"},
          {":replies, type: :unknown", "type", "invalid value for :type"},
          {":replies, nil, [unknown?: true]", "unknown?", "unknown options [:unknown?]"}
        ] do
      fragment = """
      spark 1
      fragment SparkDiagnostics.ManagedRelationships.Steps for resource do
        pipelines do
          pipeline :manage do
            change manage_relationship(#{arguments})
          end
        end
      end
      """

      diagnostics =
        Diagnostics.check([{"post.spark", resource}, {"managed_steps.spark", fragment}])

      assert [%{file: "managed_steps.spark", severity: :warning} = diagnostic] =
               Enum.filter(diagnostics, &(&1.file == "managed_steps.spark"))

      assert [%{file: "post.spark", severity: :warning, message: relationship_warning}] =
               Enum.filter(diagnostics, &(&1.file == "post.spark"))

      assert relationship_warning =~ "expects destination field `post_id`"

      assert diagnostic.message =~ message
      assert diagnostic.line == 5
      line = Enum.at(String.split(fragment, "\n"), diagnostic.line - 1)

      assert binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column) ==
               token
    end
  end

  test "keyword and map filters validate the same fields as native Ash" do
    source = """
    spark 1
    resource SparkDiagnostics.StructuredFilters.Post do
      domain SparkDiagnostics.StructuredFilters
      storage ets
      ets do private? true end

      resource do
        base_filter [enabled?: true]
      end

      attributes do
        uuid_primary_key :id
        attribute :enabled?, :boolean, public?: true
        attribute :title, :string, public?: true
        attribute :private_note, :string
        attribute :unfilterable, :string, public?: true, filterable?: false
      end

      relationships do
        has_many :visible_comments, SparkDiagnostics.StructuredFilters.Comment do
          filter [visible?: true]
        end
      end

      actions do
        defaults [:read, create: [:enabled?, :title]]

        read :listed do
          filter [visible_comments: [body: "Visible"]]
          prepare build(filter: %{enabled?: true}, filter_input: %{title: "Listed"})
        end

        update :retitle do
          accept [:title]
          change filter([enabled?: true])
        end
      end

      aggregates do
        count :visible_count, :visible_comments do
          filter %{body: "Visible"}
        end
      end
    end

    resource SparkDiagnostics.StructuredFilters.Comment do
      domain SparkDiagnostics.StructuredFilters
      storage ets
      ets do private? true end

      attributes do
        uuid_primary_key :id
        attribute :post_id, :uuid
        attribute :visible?, :boolean
        attribute :body, :string
      end

      actions do
        defaults [:read, create: [:post_id, :visible?, :body]]
      end
    end
    """

    file = "structured_filters.spark"
    post = SparkDiagnostics.StructuredFilters.Post
    comment = SparkDiagnostics.StructuredFilters.Comment

    on_exit(fn ->
      for module <- [post, comment, SparkDiagnostics.StructuredFilters] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [] = Diagnostics.check([{file, source}])

    listed = Ash.create!(post, %{enabled?: true, title: "Listed"})
    hidden = Ash.create!(post, %{enabled?: true, title: "Hidden"})

    for parent <- [listed, hidden] do
      Ash.create!(comment, %{post_id: parent.id, visible?: true, body: "Visible"})
      Ash.create!(comment, %{post_id: parent.id, visible?: false, body: "Visible"})
    end

    assert [%{id: id, visible_count: 1}] =
             post |> Ash.Query.for_read(:listed) |> Ash.Query.load(:visible_count) |> Ash.read!()

    assert id == listed.id
    assert %{title: "Changed"} = Ash.update!(listed, %{title: "Changed"}, action: :retitle)

    for {before, replacement, token} <- [
          {"base_filter [enabled?", "base_filter [missing_base", "missing_base"},
          {"filter [visible?:", "filter [missing_relationship:", "missing_relationship"},
          {"filter([enabled?:", "filter([missing_update:", "missing_update"},
          {"filter: %{enabled?", "filter: %{unfilterable", "unfilterable"},
          {~s|body: "Visible"]]|, ~s|body: [equals_typo: "Visible"]]]|, "equals_typo"},
          {"visible_comments: [body:", "visible_comments: [missing_nested:", "missing_nested"},
          {"filter: %{enabled?", "filter: %{missing_preparation", "missing_preparation"},
          {"filter_input: %{title:", "filter_input: %{private_note:", "private_note"},
          {"filter %{body:", "filter %{missing_aggregate:", "missing_aggregate"}
        ] do
      invalid = String.replace(source, before, replacement)

      assert [%{file: ^file, severity: :error, message: message} = diagnostic] =
               Diagnostics.check([{file, invalid}])

      assert message =~ token
      line = invalid |> String.split("\n") |> Enum.at(diagnostic.line - 1)

      assert binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column) ==
               token
    end
  end

  test "an unloaded domain resource does not crash policy diagnostics" do
    source = """
    spark 1
    domain SparkDiagnostics.ExternalResourceDomain do
      resources do
        resource SparkDiagnostics.UncompiledResource
      end
    end
    """

    on_exit(fn ->
      :code.purge(SparkDiagnostics.ExternalResourceDomain)
      :code.delete(SparkDiagnostics.ExternalResourceDomain)
    end)

    assert [%{file: "external_resource.spark", severity: :warning, message: message}] =
             Diagnostics.check([{"external_resource.spark", source}])

    assert message =~ "SparkDiagnostics.UncompiledResource"
  end

  test "policy expressions report source calls across local, fragment, and domain policies" do
    post = """
    spark 1
    resource SparkDiagnostics.PolicyExpression.Post do
      domain SparkDiagnostics.PolicyExpression
      storage ets
      use_options fragments: [SparkDiagnostics.PolicyExpression.Shared]
      attributes do
        uuid_primary_key :id
        attribute :title, :string, public?: true
      end
      actions do defaults [:read] end
      policies do
        policy_group [action_type(:read), expr(unknown_group(title))] do
          policy expr(unknown_local(title)) do
            authorize_if expr(unknown_check(title))
          end
        end
      end
      field_policies do
        field_policy :title do
          condition expr(unknown_field(title))
          authorize_if always()
        end
      end
    end
    resource SparkDiagnostics.PolicyExpression.Other do
      domain SparkDiagnostics.PolicyExpression
      storage ets
      attributes do uuid_primary_key :id end
      actions do defaults [:read] end
      policies do policy always() do authorize_if always() end end
    end
    """

    fragment = """
    spark 1
    fragment SparkDiagnostics.PolicyExpression.Shared for resource do
      policies do
        policy action_type(:read) do
          forbid_if expr(unknown_fragment(title))
        end
      end
    end
    """

    domain = """
    spark 1
    domain SparkDiagnostics.PolicyExpression do
      use_options fragments: [SparkDiagnostics.PolicyExpression.DomainPolicies]
      policies do
        policy_group resource(SparkDiagnostics.PolicyExpression.Post) do
          policy expr(title == actor(:name)) do
            forbid_unless expr(unknown_domain(title))
          end
        end
      end
    end
    """

    domain_fragment = """
    spark 1
    fragment SparkDiagnostics.PolicyExpression.DomainPolicies for domain do
      policies do
        policy resource(SparkDiagnostics.PolicyExpression.Post) do
          authorize_unless expr(unknown_domain_fragment(title))
        end
      end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.PolicyExpression.Post,
            SparkDiagnostics.PolicyExpression.Other,
            SparkDiagnostics.PolicyExpression.Shared,
            SparkDiagnostics.PolicyExpression.DomainPolicies,
            SparkDiagnostics.PolicyExpression
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    sources = %{
      "policy_post.spark" => post,
      "policy_shared.spark" => fragment,
      "policy_domain.spark" => domain,
      "policy_domain_fragment.spark" => domain_fragment
    }

    diagnostics = Diagnostics.check(Enum.to_list(sources))

    assert length(diagnostics) == 7

    calls =
      for diagnostic <- diagnostics do
        assert diagnostic.severity == :error
        line = sources[diagnostic.file] |> String.split("\n") |> Enum.at(diagnostic.line - 1)
        name = binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)

        assert diagnostic.message =~
                 "No such function #{name} for resource SparkDiagnostics.PolicyExpression.Post"

        {diagnostic.file, name}
      end

    assert Enum.sort(calls) == [
             {"policy_domain.spark", "unknown_domain"},
             {"policy_domain_fragment.spark", "unknown_domain_fragment"},
             {"policy_post.spark", "unknown_check"},
             {"policy_post.spark", "unknown_field"},
             {"policy_post.spark", "unknown_group"},
             {"policy_post.spark", "unknown_local"},
             {"policy_shared.spark", "unknown_fragment"}
           ]
  end

  test "compiled expression functions follow the live resource's selected data layer" do
    source = """
    spark 1
    fragment SparkDiagnostics.ExpressionStore for resource do
      use_options data_layer: Ash.SparkFile.DiagnosticsTest.FunctionDataLayer
    end
    resource SparkDiagnostics.StoredExpression do
      domain SparkDiagnostics.ExpressionDomain
      use_options fragments: [SparkDiagnostics.ExpressionStore]
      attributes do
        uuid_primary_key :id
        attribute :title, :string, public?: true
        attribute :views, :integer
      end
      relationships do
        belongs_to :control, SparkDiagnostics.OtherExpression
      end
      actions do
        read :find do
          filter expr(fake_ilike(title, "first"))
        end
      end
    end
    resource SparkDiagnostics.OtherExpression do
      domain SparkDiagnostics.ExpressionDomain
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :name, :string
      end
      actions do defaults [:read] end
    end
    """

    {diagnostics, catalog} =
      Diagnostics.check_with_expression_catalog([{"store.spark", source}], [])

    refute Enum.any?(diagnostics, &(&1.severity == :error))

    for module <- [
          SparkDiagnostics.ExpressionStore,
          SparkDiagnostics.StoredExpression,
          SparkDiagnostics.OtherExpression,
          SparkDiagnostics.ExpressionDomain
        ] do
      :code.purge(module)
      :code.delete(module)
    end

    [prefix, _] = String.split(source, ~s|fake_ilike(title, "first")|)
    assert %{"SparkDiagnostics.StoredExpression" => %{"functions" => functions}} = catalog

    assert %{
             "name" => "fake_ilike",
             "module" => "Ash.Test.Manifest.FakeDataLayerFunction",
             "zero_arity" => false,
             "predicate" => true,
             "private" => false
           } in functions

    assert %{
             "name" => "private_match",
             "module" => "Ash.SparkFile.DiagnosticsTest.PrivateDataLayerPredicate",
             "zero_arity" => false,
             "predicate" => true,
             "private" => true
           } in functions

    suggest = fn prefix, document ->
      Ash.SparkFile.Completion.items(prefix, [], %{}, fn -> [document] end, document, fn ->
        %{expression_functions: catalog}
      end)
      |> Enum.map(& &1.label)
    end

    items =
      Ash.SparkFile.Completion.items(prefix, [], %{}, fn -> [source] end, source, fn ->
        %{expression_functions: catalog}
      end)

    assert %{label: "fake_ilike", detail: "fake_ilike(:string, :string)", documentation: docs} =
             Enum.find(items, &(&1.label == "fake_ilike"))

    assert docs =~ "supplied by a data layer"

    # The catalog makes the native function's module available to completion
    # even when only the authored resource declaration is in scope.
    assert "title" in suggest.(prefix <> "fake_ilike(", source)
    refute "views" in suggest.(prefix <> "fake_ilike(", source)

    refute "fake_ilike" in suggest.(prefix <> "exists(control, ", source)

    [filter_prefix, _] = String.split(source, "filter expr(", parts: 2)
    direct = suggest.(filter_prefix <> "filter [title: [", source)
    assert "fake_ilike" in direct
    assert "private_match" in direct
    refute "layer_value" in direct

    input = suggest.(filter_prefix <> "prepare build(filter_input: [title: [", source)
    assert "fake_ilike" in input
    refute "private_match" in input
    refute "layer_value" in input

    nested = suggest.(filter_prefix <> "filter [control: [name: [", source)
    refute "fake_ilike" in nested

    switched =
      String.replace(
        source,
        "use_options fragments: [SparkDiagnostics.ExpressionStore]",
        "storage ets"
      )

    [switched_prefix, _] = String.split(switched, ~s|fake_ilike(title, "first")|)
    refute "fake_ilike" in suggest.(switched_prefix, switched)
    [switched_filter, _] = String.split(switched, "filter expr(", parts: 2)
    refute "fake_ilike" in suggest.(switched_filter <> "filter [title: [", switched)
  end

  test "expression keyword warnings identify each misspelling and invalid static value" do
    source = """
    spark 1
    resource SparkDiagnostics.KeywordOptions.Post do
      domain SparkDiagnostics.KeywordOptions
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string
        attribute :trim, :boolean
        attribute :words, {:array, :string}
      end
      actions do
        update :split do
          change atomic_update(:words, expr(string_split(title, " ", trim?: atomic_ref(:title))))
        end
      end

      relationships do
        belongs_to :author, SparkDiagnostics.KeywordOptions.Author
      end

      calculations do
        calculate :inline, {:array, :string}, expr(string_split(title, " ", trm?: true, trim?: "false"))
        calculate :explicit, {:array, :string}, expr(string_split(title, " ", [
          trim?:
            :unknown
        ]))
        calculate :piped, {:array, :string}, expr(title |> string_split(" ", trimme?: true))
        calculate :valid, {:array, :string}, expr(string_split(title, " ", trim?: true))
        calculate :dynamic, {:array, :string}, expr(string_split(title, " ", trim?: trim))
        calculate :list, {:array, :string}, expr(string_split(title, " ", trim?: [true, false]))
        calculate :map, {:array, :string}, expr(string_split(title, " ", trim?: %{enabled: true}))
        calculate :tuple, {:array, :string}, expr(string_split(title, " ", trim?: {true, false}))
        calculate :negative, {:array, :string}, expr(string_split(title, " ", trim?: -1))
        calculate :wrong_field, {:array, :string}, expr(string_split(title, " ", trim?: title))
        calculate :explicit_ref, {:array, :string}, expr(string_split(title, " ", trim?: ref(:title)))
        calculate :related_field, {:array, :string}, expr(string_split(title, " ", trim?: author.bio))
        calculate :valid_related_field, {:array, :string}, expr(string_split(title, " ", trim?: author.strip))
        calculate :explicit_related_ref, {:array, :string}, expr(string_split(title, " ", trim?: ref([:author], :bio)))
        calculate :typed_argument, {:array, :string}, expr(string_split(title, " ", trim?: arg(:strip))) do
          argument :strip, :boolean
        end
      end
    end

    resource SparkDiagnostics.KeywordOptions.Author do
      domain SparkDiagnostics.KeywordOptions
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :bio, :string
        attribute :strip, :boolean
      end
      actions do defaults [:read] end
    end
    """

    diagnostics = Diagnostics.check([{"expression_keywords.spark", source}])

    assert Enum.map(diagnostics, fn warning ->
             token = source |> String.split("\n") |> Enum.at(warning.line - 1)
             span = binary_part(token, warning.column, warning.end_column - warning.column)
             {warning.severity, span, warning.message}
           end) == [
             {:warning, "trm?", "Unknown option `trm?` for expression function `string_split`."},
             {:warning, ~s("false"),
              "Option `trim?` for expression function `string_split` expects :boolean."},
             {:warning, ":unknown",
              "Option `trim?` for expression function `string_split` expects :boolean."},
             {:warning, "trimme?",
              "Unknown option `trimme?` for expression function `string_split`."},
             {:warning, "[true, false]",
              "Option `trim?` for expression function `string_split` expects :boolean."},
             {:warning, "%{enabled: true}",
              "Option `trim?` for expression function `string_split` expects :boolean."},
             {:warning, "{true, false}",
              "Option `trim?` for expression function `string_split` expects :boolean."},
             {:warning, "-1",
              "Option `trim?` for expression function `string_split` expects :boolean."},
             {:warning, "title",
              "Option `trim?` for expression function `string_split` expects :boolean."},
             {:warning, "ref(:title)",
              "Option `trim?` for expression function `string_split` expects :boolean."},
             {:warning, "author.bio",
              "Option `trim?` for expression function `string_split` expects :boolean."},
             {:warning, "ref([:author], :bio)",
              "Option `trim?` for expression function `string_split` expects :boolean."},
             {:warning, "atomic_ref(:title)",
              "Option `trim?` for expression function `string_split` expects :boolean."}
           ]
  end

  test "option types use helper results and the enclosing action or calculation arguments" do
    source = """
    spark 1
    resource SparkDiagnostics.ComputedOptions.Post do
      domain SparkDiagnostics.ComputedOptions
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      calculations do
        calculate :length_value, {:array, :string}, expr(string_split(title, " ", trim?: string_length(title)))
        calculate :explicit, {:array, :string}, expr(string_split(title, " ", trim?: call(:string_length, title)))
        calculate :piped, {:array, :string}, expr(string_split(title, " ", trim?: (title |> string_length())))
        calculate :operator, {:array, :string}, expr(string_split(title, " ", trim?: string_length(title) + 1))
        calculate :typed_argument, {:array, :string}, expr(string_split(title, " ", trim?: arg(:input))) do
          argument :input, :string
        end
        calculate :dotted_argument, {:array, :string}, expr(string_split(title, " ", trim?: arg.input)) do
          argument :input, :string
        end
        calculate :boolean_argument, {:array, :string}, expr(string_split(title, " ", trim?: arg(:input))) do
          argument :input, :boolean
        end
        calculate :boolean_result, {:array, :string}, expr(string_split(title, " ", trim?: is_nil(title)))
        calculate :count_chars, :integer, expr(string_length(title)) do
          argument :unit, :atom, default: :bytes
        end
        calculate :calculated_option, {:array, :string}, expr(string_split(title, " ", trim?: count_chars(unit: :bytes)))
      end
      actions do
        read :with_filter do
          argument :trim, :string
          filter expr(string_split(title, " ", trim?: arg(:trim)) == ["ash"])
        end
        read :with_preparation do
          argument :trim, :string
          prepare build(filter: expr(string_split(title, " ", trim?: arg.trim) == ["ash"]))
        end
      end
    end
    """

    diagnostics = Diagnostics.check([{"computed_expression_options.spark", source}])
    lines = String.split(source, "\n")

    assert Enum.map(diagnostics, fn item ->
             line = Enum.at(lines, item.line - 1)
             assert item.severity == :warning

             assert item.message ==
                      "Option `trim?` for expression function `string_split` expects :boolean."

             binary_part(line, item.column, item.end_column - item.column)
           end) == [
             "string_length(title)",
             "call(:string_length, title)",
             "(title |> string_length())",
             "string_length(title) + 1",
             "arg(:input)",
             "arg.input",
             "count_chars(unit: :bytes)",
             "arg(:trim)",
             "arg.trim"
           ]
  end

  test "registered custom expressions supply keyword diagnostics and completion" do
    source = """
    spark 1
    resource SparkDiagnostics.KeywordOptions.CustomExpression do
      domain SparkDiagnostics.KeywordOptions
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      calculations do
        calculate :typo, :string, expr(case_fold(title, enabld?: true))
        calculate :bad_value, :string, expr(case_fold(title, enabled?: [true]))
        calculate :valid, :string, expr(case_fold(title, enabled?: true))
      end
    end
    """

    assert [%{severity: :warning, message: unknown}, %{severity: :warning, message: invalid}] =
             Diagnostics.check([{"custom_expression_options.spark", source}])

    assert unknown == "Unknown option `enabld?` for expression function `case_fold`."
    assert invalid == "Option `enabled?` for expression function `case_fold` expects :boolean."

    [prefix, _] = String.split(source, "enabld?: true", parts: 2)
    assert Enum.any?(Ash.SparkFile.Completion.items(prefix), &(&1.label == "enabled?"))
  end

  test "option diagnostics use the active data layer's function signature" do
    source = """
    spark 1
    resource SparkDiagnostics.KeywordOptions.CustomLayer do
      domain SparkDiagnostics.KeywordOptions
      use_options data_layer: Ash.SparkFile.DiagnosticsTest.FunctionDataLayer
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end

      calculations do
        calculate :custom, :string, expr(layer_value(title, widht: 4))
        calculate :bad_width, :string, expr(layer_value(title, width: true))
        calculate :valid, :string, expr(layer_value(title, width: 4))
      end
    end
    """

    assert [%{severity: :warning, message: unknown}, %{severity: :warning, message: invalid}] =
             Diagnostics.check([{"layer_expression_options.spark", source}])

    assert unknown == "Unknown option `widht` for expression function `layer_value`."
    assert invalid == "Option `width` for expression function `layer_value` expects :integer."
  end

  test "keyword diagnostics follow resource scopes inside exists, parent, and inline aggregates" do
    source = """
    spark 1
    alias SparkDiagnostics.RelatedKeywordScope.Post.Comment, as: Related
    resource SparkDiagnostics.RelatedKeywordScope.Post do
      alias Related, as: Child
      domain SparkDiagnostics.RelatedKeywordScope
      use_options data_layer: Ash.Test.Expressions.ScopedDataLayer
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      relationships do
        has_many :comments, SparkDiagnostics.RelatedKeywordScope.Post.Comment
      end
      calculations do
        calculate :direct_count, :integer, expr(count(comments, filter: expr(
          scope_value(text, width: 4) == parent(scope_value(title, root?: true))
        )))
        calculate :query_count, :integer, expr(count(Child, [query: [filter: expr(
          scope_value(text, width: "wide") == text
        )]]))
        calculate :joined_count, :integer, expr(count([:comments, :post], join_filters: %{
          comments: expr(scope_value(text, wdith: 4) == text),
          [:comments, :post] => expr(
            scope_value(title, root?: true) == parent(scope_value(text, width: 4))
          )
        }))
        calculate :piped_count, :integer, expr(comments |> count(filter: expr(
          scope_value(text, width: 4) == parent(scope_value(title, root?: true))
        )))
        calculate :piped_path, :integer, expr(([:comments])
          |> count([query: [filter: expr(scope_value(text, width: "piped") == text)]]))
        calculate :piped_module, :integer, expr(__MODULE__.Comment
          |> count(filter: expr(scope_value(text, width: 17) == text)))
        calculate :qualified_count, :integer, expr(comments.count(post, filter: expr(
          scope_value(title, root?: true) == parent(scope_value(text, width: 12))
        )))
        calculate :explicit_related, :string, expr(call(:comments.scope_value, text, width: "related"))
        calculate :literal_dotted, :string, expr(call(:"comments.scope_value", title, root?: []))
        calculate :explicit_piped, :string, expr(title |> call(:scope_value, roott?: true))
        calculate :explicit_aggregate, :integer, expr(comments |> call(:count, filter: expr(
          call(:"scope_value", text, width: "explicit") == text
        )))
      end
      actions do
        defaults [:read]
        read :find do
          filter expr(
            exists(comments, scope_value(text, width: 4) == text
              and scope_value(text, widht: 4) == text
              and parent(scope_value(title, root?: true))
                == parent(scope_value(title, rooot?: true)))
            and scope_value(title, root?: true) == title
            and exists([:comments], scope_value(text, width: 4) == text)
            and comments.exists(post, scope_value(title, root?: true) == title)
            and exists(comments, exists(post, scope_value(title, root?: true)
              == parent(parent(scope_value(title, root?: true)))))
          )
        end
        read :find_unrelated do
          filter expr(exists(SparkDiagnostics.RelatedKeywordScope.Post.Comment, scope_value(text, width: false) == text))
        end
        read :find_aliased do
          filter expr(exists(Child, scope_value(text, widht: 7) == text))
        end
        read :find_piped do
          filter expr(false or Child |> exists(scope_value(text, width: "exists") == text))
        end
        read :find_relative do
          filter expr(exists(__MODULE__.Comment, scope_value(text, width: "bad") == text))
        end
      end
    end

    resource SparkDiagnostics.RelatedKeywordScope.Post.Comment do
      domain SparkDiagnostics.RelatedKeywordScope
      use_options data_layer: Ash.Test.Expressions.ScopedDataLayer
      attributes do
        uuid_primary_key :id
        attribute :text, :string
      end
      relationships do
        belongs_to :post, SparkDiagnostics.RelatedKeywordScope.Post
      end
      actions do defaults [:read] end
    end
    """

    {diagnostics, catalog} =
      Diagnostics.check_with_expression_catalog([{"related_keyword_scope.spark", source}], [])

    lines = String.split(source, "\n")

    assert Enum.map(diagnostics, fn warning ->
             token = Enum.at(lines, warning.line - 1)

             span =
               binary_part(
                 token,
                 warning.column || 0,
                 (warning.end_column || 0) - (warning.column || 0)
               )

             {warning.severity, span, warning.message}
           end) == [
             {:warning, ~s("wide"),
              "Option `width` for expression function `scope_value` expects :integer."},
             {:warning, "wdith", "Unknown option `wdith` for expression function `scope_value`."},
             {:warning, ~s("piped"),
              "Option `width` for expression function `scope_value` expects :integer."},
             {:warning, ~s("related"),
              "Option `width` for expression function `scope_value` expects :integer."},
             {:warning, "[]",
              "Option `root?` for expression function `comments.scope_value` expects :boolean."},
             {:warning, "roott?",
              "Unknown option `roott?` for expression function `scope_value`."},
             {:warning, ~s("explicit"),
              "Option `width` for expression function `scope_value` expects :integer."},
             {:warning, "widht", "Unknown option `widht` for expression function `scope_value`."},
             {:warning, "rooot?",
              "Unknown option `rooot?` for expression function `scope_value`."},
             {:warning, "false",
              "Option `width` for expression function `scope_value` expects :integer."},
             {:warning, "widht", "Unknown option `widht` for expression function `scope_value`."},
             {:warning, ~s("exists"),
              "Option `width` for expression function `scope_value` expects :integer."},
             {:warning, ~s("bad"),
              "Option `width` for expression function `scope_value` expects :integer."}
           ]

    suggest = fn preceding ->
      [prefix, _] = String.split(source, preceding, parts: 2)

      Ash.SparkFile.Completion.items(prefix, [], %{}, fn -> [source] end, source, fn ->
        %{expression_functions: catalog}
      end)
      |> Enum.map(& &1.label)
    end

    assert "width" in suggest.("widht: 4")
    refute "root?" in suggest.("widht: 4")
    assert "root?" in suggest.("rooot?: true")
    refute "width" in suggest.("rooot?: true")
    assert "width" in suggest.("widht: 7")
    refute "root?" in suggest.("widht: 7")
    assert "width" in suggest.(~s(width: "bad"))
    assert "width" in suggest.(~s(width: "wide"))
    refute "root?" in suggest.(~s(width: "wide"))
    assert "width" in suggest.("wdith: 4")
    assert "width" in suggest.("width: 12")
    refute "root?" in suggest.("width: 12")
    assert "width" in suggest.(~s(width: "piped"))
    refute "root?" in suggest.(~s(width: "piped"))
    assert "width" in suggest.(~s(width: "exists"))
    assert "width" in suggest.(~s(width: "related"))
    assert "root?" in suggest.("root?: []")
    refute "width" in suggest.("root?: []")
    assert "root?" in suggest.("roott?: true")
    assert "width" in suggest.(~s(width: "explicit"))
  end

  test "upsert conditions locate unknown calls in block and inline expressions" do
    source = """
    spark 1
    resource SparkDiagnostics.UpsertCondition do
      domain SparkDiagnostics.Upsert
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      actions do
        defaults [:read]
        create :save do
          upsert? true
          upsert_condition expr(title != upsert_conflict(:title) and unknown_block(title))
        end
        create :replace, upsert?: true,
          upsert_condition: expr(title != upsert_conflict(:title) and unknown_inline(title))
      end
    end
    """

    on_exit(fn ->
      for module <- [SparkDiagnostics.Upsert, SparkDiagnostics.UpsertCondition] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    lines = String.split(source, "\n")
    diagnostics = Diagnostics.check([{"upsert.spark", source}])

    assert length(diagnostics) == 2

    for {diagnostic, name} <- Enum.zip(diagnostics, ["unknown_block", "unknown_inline"]) do
      assert %{file: "upsert.spark", severity: :error} = diagnostic
      line = Enum.at(lines, diagnostic.line - 1)

      assert binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column) ==
               name

      assert diagnostic.message =~ "No such function #{name}"
    end
  end

  test "native aggregate diagnostics underline paths, fields, join hops, and read actions" do
    source = """
    spark 1
    resource SparkDiagnostics.AggregateReferences.Child do
      domain SparkDiagnostics.AggregateReferences
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :score, :integer
      end
      actions do
        defaults [read, create: []]
        read :search do argument :subject, :string, allow_nil?: false end
      end
      relationships do belongs_to :parent, SparkDiagnostics.AggregateReferences.Parent end
    end
    resource SparkDiagnostics.AggregateReferences.Parent do
      domain SparkDiagnostics.AggregateReferences
      storage ets
      attributes do uuid_primary_key :id end
      actions do defaults [:read] end
      relationships do has_many :children, SparkDiagnostics.AggregateReferences.Child end
      aggregates do
        first :bad_field, :children, :scroe
        count :bad_relationship_field, :children, field: :parent
        count :bad_hop, [:children, :typo]
        count :repeated_hop, [:children, :children]
        count :bad_action, :children, read_action: :create
        count :bad_required, :children do
          read_action :search
        end
        count :bad_join, :children do
          join_filter [:chilren], expr(true)
        end
      end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.AggregateReferences,
            SparkDiagnostics.AggregateReferences.Child,
            SparkDiagnostics.AggregateReferences.Parent
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    diagnostics =
      Diagnostics.check([{"aggregate_references.spark", source}]) |> Enum.sort_by(& &1.line)

    assert Enum.all?(diagnostics, &(&1.severity == :warning))

    assert Enum.map(diagnostics, fn diagnostic ->
             line = Enum.at(String.split(source, "\n"), diagnostic.line - 1)
             binary_part(line, diagnostic.column, diagnostic.end_column - diagnostic.column)
           end) == [":scroe", ":parent", ":typo", ":children", ":create", ":search", ":chilren"]

    repeated = Enum.at(diagnostics, 3)
    repeated_line = Enum.at(String.split(source, "\n"), repeated.line - 1)
    assert {repeated.column, 9} == List.last(:binary.matches(repeated_line, ":children"))

    assert Enum.any?(diagnostics, &(&1.message =~ "requires arguments [:subject]"))
  end

  test "aggregate filter diagnostics resolve target and join expressions in their own scopes" do
    source = """
    spark 1
    resource SparkDiagnostics.AggregateScope.Post do
      domain SparkDiagnostics.AggregateScope
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      actions do defaults [:read] end
      relationships do
        has_many :comments, SparkDiagnostics.AggregateScope.Comment
      end
      aggregates do
        count :selected, [:comments, :author] do
          filter expr(name != parent(title) and unknown_target(name))
          join_filter :comments, expr(text != parent(title) and unknown_join(text))
          join_filter [:comments, :author], expr(
            name != parent(text) and name != parent(parent(title)) and unknown_nested(name)
          )
        end
        count :direct, SparkDiagnostics.AggregateScope.Author,
          filter: expr(name == parent(title) and unknown_direct(name))
      end
    end
    resource SparkDiagnostics.AggregateScope.Comment do
      domain SparkDiagnostics.AggregateScope
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :post_id, :uuid
        attribute :text, :string
      end
      actions do defaults [:read] end
      relationships do
        belongs_to :author, SparkDiagnostics.AggregateScope.Author
      end
    end
    resource SparkDiagnostics.AggregateScope.Author do
      domain SparkDiagnostics.AggregateScope
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :name, :string
      end
      actions do defaults [:read] end
    end
    """

    on_exit(fn ->
      for module <- [
            SparkDiagnostics.AggregateScope,
            SparkDiagnostics.AggregateScope.Post,
            SparkDiagnostics.AggregateScope.Comment,
            SparkDiagnostics.AggregateScope.Author
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    expected =
      for {call, resource} <- [
            {"unknown_target", "Author"},
            {"unknown_join", "Comment"},
            {"unknown_nested", "Author"},
            {"unknown_direct", "Author"}
          ] do
        {line, number} =
          source
          |> String.split("\n")
          |> Enum.with_index(1)
          |> Enum.find(fn {line, _} -> String.contains?(line, call) end)

        {column, length} = :binary.match(line, call)
        {number, column, column + length, call, resource}
      end

    assert diagnostics = Diagnostics.check([{"aggregate_filters.spark", source}])

    assert length(diagnostics) == length(expected)

    for {diagnostic, {line, column, end_column, call, resource}} <-
          Enum.zip(Enum.sort_by(diagnostics, & &1.line), expected) do
      assert %{
               file: "aggregate_filters.spark",
               line: ^line,
               column: ^column,
               end_column: ^end_column,
               severity: :error,
               message: message
             } = diagnostic

      assert message =~
               "No such function #{call} for resource SparkDiagnostics.AggregateScope.#{resource}"
    end
  end

  test "the effective base filter reports its unknown function in the overriding fragment" do
    note = """
    spark 1
    resource SparkDiagnostics.BaseFilter.Note do
      storage embedded
      use_options fragments: [SparkDiagnostics.BaseFilter.Scope]
      resource do
        base_filter expr(ignored_filter(title))
      end
      attributes do attribute :title, :string end
    end
    """

    fragment = """
    spark 1
    fragment SparkDiagnostics.BaseFilter.Scope for resource do
      resource do
        base_filter expr(unknown_scope(title))
      end
    end
    """

    on_exit(fn ->
      for module <- [SparkDiagnostics.BaseFilter.Note, SparkDiagnostics.BaseFilter.Scope] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    line = fragment |> String.split("\n") |> Enum.at(3)
    {column, length} = :binary.match(line, "unknown_scope")
    end_column = column + length
    diagnostics = Diagnostics.check([{"note.spark", note}, {"scope.spark", fragment}])

    assert [
             %{
               file: "scope.spark",
               line: 4,
               column: ^column,
               end_column: ^end_column,
               severity: :error,
               message: message
             }
           ] = Enum.filter(diagnostics, &(&1.severity == :error))

    assert message =~ "No such function unknown_scope"

    assert [%{file: "scope.spark", line: 4, column: 4, message: warning}] =
             Enum.filter(diagnostics, &(&1.severity == :warning))

    assert warning =~ "resource.base_filter is being overwritten"
  end

  test "a valid Reactor emits no diagnostics" do
    source = """
    spark 1

    reactor SparkDiagnostics.Warning do
      input :value
      collect :output do
        argument :value, input(value)
      end
      return output
    end
    """

    on_exit(fn ->
      :code.purge(SparkDiagnostics.Warning)
      :code.delete(SparkDiagnostics.Warning)
    end)

    assert Diagnostics.check([{"warnings.spark", source}]) == []
  end

  test "domain and resource configuration warnings identify their own Spark declarations" do
    keys = [:validate_domain_config_inclusion?, :validate_domain_resource_inclusion?]
    original = Enum.map(keys, &{&1, Application.fetch_env(:ash, &1)})

    on_exit(fn ->
      Enum.each(original, fn
        {key, {:ok, value}} -> Application.put_env(:ash, key, value)
        {key, :error} -> Application.delete_env(:ash, key)
      end)

      for module <- [
            SparkDiagnostics.DomainWarnings,
            SparkDiagnostics.Unregistered,
            SparkDiagnostics.GeneratedDomain,
            SparkDiagnostics.Article
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    Enum.each(keys, &Application.put_env(:ash, &1, true))

    sources = [
      {"domain.spark",
       """
       spark 1

       domain SparkDiagnostics.DomainWarnings do
       end
       """},
      {"resource.spark",
       """
       spark 1
       resource SparkDiagnostics.Unregistered do
         domain SparkDiagnostics.DomainWarnings external
         storage ets
         attributes do uuid_primary_key :id end
         actions do defaults [:read] end
       end
       """},
      {"generated_domain.spark",
       """
       spark 1
       resource SparkDiagnostics.Article do
         storage ets
         domain SparkDiagnostics.GeneratedDomain
         attributes do uuid_primary_key :id end
         actions do defaults [:read] end
       end
       """}
    ]

    {diagnostics, _output} =
      ExUnit.CaptureIO.with_io(:stderr, fn -> Diagnostics.check(sources) end)

    for {file, line, column, end_column, prefix} <- [
          {"domain.spark", 3, 0, 6, "Domain SparkDiagnostics.DomainWarnings is not present in"},
          {"resource.spark", 2, 0, 8, "Resource SparkDiagnostics.Unregistered is not present in"},
          {"generated_domain.spark", 4, 2, 8,
           "Domain SparkDiagnostics.GeneratedDomain is not present in"}
        ] do
      warning = Enum.find(diagnostics, &String.starts_with?(&1.message, prefix))

      assert %{
               file: ^file,
               line: ^line,
               column: ^column,
               end_column: ^end_column,
               severity: :warning
             } = warning
    end

    assert %{file: "resource.spark", line: 3, column: 9, end_column: 40, severity: :warning} =
             Enum.find(
               diagnostics,
               &String.contains?(&1.message, "domain does not accept this resource")
             )
  end

  test "external domain warnings point to the selected module in resource declarations" do
    source = """
    spark 1
    domain SparkDiagnostics.Admission do
      use_options validate_config_inclusion?: false
    end

    resource SparkDiagnostics.Refused do
      use_options domain: SparkDiagnostics.Admission
      storage ets
      attributes do uuid_primary_key :id end
    end

    resource SparkDiagnostics.InvalidDomain do
      use_options do domain String end
      storage ets
      attributes do uuid_primary_key :id end
    end

    resource SparkDiagnostics.UnavailableDomain do
      domain SparkDiagnostics.MissingDomain external
      storage ets
      attributes do uuid_primary_key :id end
    end
    """

    file = "domain_admission.spark"

    {diagnostics, _output} =
      ExUnit.CaptureIO.with_io(:stderr, fn -> Diagnostics.check([{file, source}]) end)

    assert length(diagnostics) == 3

    for {line, name, detail} <- [
          {7, "SparkDiagnostics.Admission", "domain does not accept this resource"},
          {13, "String", "String is not an Ash domain"},
          {19, "SparkDiagnostics.MissingDomain", "Could not load Ash domain"}
        ] do
      assert %{
               file: ^file,
               column: start,
               end_column: finish,
               severity: :warning,
               message: message
             } =
               Enum.find(diagnostics, &(&1.line == line))

      assert message =~ detail

      assert binary_part(Enum.at(String.split(source, "\n"), line - 1), start, finish - start) ==
               name
    end

    accepted =
      String.replace(
        source,
        "use_options validate_config_inclusion?: false",
        "use_options validate_config_inclusion?: false\n  resources do allow_unregistered? true end"
      )

    {diagnostics, _output} =
      ExUnit.CaptureIO.with_io(:stderr, fn -> Diagnostics.check([{file, accepted}]) end)

    refute Enum.any?(
             diagnostics,
             &String.contains?(&1.message, "domain does not accept this resource")
           )
  end

  test "domain admission warnings identify each relationship reference across Spark files" do
    source = """
    spark 1
    alias SparkDiagnostics.RelationshipAdmission.Excluded, as: Excluded
    alias SparkDiagnostics.RelationshipAdmission.Main, as: Main
    alias SparkDiagnostics.RelationshipAdmission.Rejecting, as: Rejecting
    alias SparkDiagnostics.RelationshipAdmission.Owner, as: Owner
    alias SparkDiagnostics.RelationshipAdmission.Point, as: Point
    domain SparkDiagnostics.RelationshipAdmission.Rejecting do
      use_options validate_config_inclusion?: false
    end
    resource SparkDiagnostics.RelationshipAdmission.Owner do
      domain Main
      storage ets
      use_options fragments: [SparkDiagnostics.RelationshipAdmission.Scope]
      attributes do uuid_primary_key :id end
    end
    resource SparkDiagnostics.RelationshipAdmission.Point do
      domain Main
      storage ets
      attributes do uuid_primary_key :id end
    end
    resource SparkDiagnostics.RelationshipAdmission.Excluded do
      domain nil
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :owner_id, :uuid
      end
    end
    resource SparkDiagnostics.RelationshipAdmission.Link do
      domain nil
      storage ets
      attributes do uuid_primary_key :id end
      relationships do
        belongs_to :owner, Owner
        belongs_to :point, Point
      end
    end
    """

    fragment = """
    spark 1
    alias SparkDiagnostics.RelationshipAdmission.Excluded, as: Excluded
    alias SparkDiagnostics.RelationshipAdmission.Link, as: Link
    alias SparkDiagnostics.RelationshipAdmission.Point, as: Point
    alias SparkDiagnostics.RelationshipAdmission.Rejecting, as: Rejecting
    fragment SparkDiagnostics.RelationshipAdmission.Scope for resource do
      relationships do
        has_many :explicit, Excluded, domain: Rejecting
        has_one :implicit, Excluded
        has_one :wrong_domain, Excluded do
          domain String
        end
        many_to_many :points, Point do
          through Link
        end
      end
    end
    """

    {diagnostics, _output} =
      ExUnit.CaptureIO.with_io(:stderr, fn ->
        Diagnostics.check([{"owner.spark", source}, {"scope.spark", fragment}])
      end)

    assert length(diagnostics) == 4

    for {warning, {token, message}} <-
          Enum.zip(Enum.sort_by(diagnostics, & &1.line), [
            {"Rejecting", "is not accepted by domain"},
            {"Excluded", "is not accepted by domain"},
            {"String", "is not a valid `Ash.Domain`"},
            {"Link", "for autogenerated join relationship"}
          ]) do
      assert %{file: "scope.spark", severity: :warning, message: detail} = warning
      assert detail =~ message

      line = Enum.at(String.split(fragment, "\n"), warning.line - 1)
      assert binary_part(line, warning.column, warning.end_column - warning.column) == token
    end
  end

  test "primary read warnings point to the action even when host debug info is disabled" do
    debug_info = Code.get_compiler_option(:debug_info)
    on_exit(fn -> Code.put_compiler_option(:debug_info, debug_info) end)

    source = """
    spark 1
    resource SparkDiagnostics.PrimaryRead do
      storage embedded
      attributes do attribute :title, :string end
      actions do
        read :list do
          primary? true
          argument :match, :string
          filter expr(title == ^arg(:match))
        end
      end
    end
    """

    on_exit(fn ->
      :code.purge(SparkDiagnostics.PrimaryRead)
      :code.delete(SparkDiagnostics.PrimaryRead)
    end)

    for annotated? <- [true, false] do
      Code.put_compiler_option(:debug_info, annotated?)

      {diagnostics, _output} =
        ExUnit.CaptureIO.with_io(:stderr, fn ->
          Diagnostics.check([{"primary_read.spark", source}])
        end)

      assert Code.get_compiler_option(:debug_info) == annotated?

      warnings = Enum.filter(diagnostics, &String.starts_with?(&1.message, "Primary read action"))
      assert length(warnings) == 2

      for warning <- warnings do
        assert %{
                 file: "primary_read.spark",
                 line: 6,
                 column: 4,
                 end_column: 8,
                 severity: :warning
               } = warning
      end
    end
  end

  test "atomic verifier warnings underline the explicit update action name" do
    source = """
    spark 1
    resource SparkDiagnostics.AtomicUpdate do
      domain nil
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :matrix, {:array, {:array, :integer}}, public?: true
      end
      actions do
        update :edit do
          require_atomic? true
          accept [:matrix]
        end
        update :edit_without_atomicity do
          require_atomic? false
          accept [:matrix]
        end
      end
    end
    """

    diagnostics = Diagnostics.check([{"atomic.spark", source}])

    assert [
             %{
               severity: :warning,
               file: "atomic.spark",
               line: 10,
               column: 11,
               end_column: 16,
               message: message
             }
           ] =
             diagnostics

    assert message =~ "`SparkDiagnostics.AtomicUpdate.edit` cannot be done atomically"
    assert message =~ "the attributes `matrix` cannot be updated atomically"
  end

  test "PubSub verifier warnings underline the action or transform in the publication" do
    source = """
    spark 1
    resource SparkDiagnostics.Publication.Post do
      domain nil
      storage ets
      attributes do uuid_primary_key :id end
      actions do defaults [:create] end
      pub_sub do
        module SparkDiagnostics.PubSub
        publish :missing, :missing, "posts"
        publish :create, "posts", transform: :misspelled
        publish_all :create, "separate" do
          transform transform
        end
      end
    end
    """

    on_exit(fn ->
      :code.purge(SparkDiagnostics.Publication.Post)
      :code.delete(SparkDiagnostics.Publication.Post)
    end)

    warnings = Diagnostics.check([{"publication.spark", source}])
    lines = String.split(source, "\n")

    assert warnings
           |> Enum.sort_by(& &1.line)
           |> Enum.map(fn warning ->
             token =
               lines
               |> Enum.at(warning.line - 1)
               |> binary_part(warning.column, warning.end_column - warning.column)

             {warning.line, warning.column, warning.severity, token}
           end) == [
             {9, 22, :warning, ":missing"},
             {10, 41, :warning, ":misspelled"},
             {12, 16, :warning, "transform"}
           ]
  end

  test "PubSub warns on each missing topic field in nested alternatives and constants" do
    source = """
    spark 1
    resource SparkDiagnostics.PublicationTopics.Post do
      domain nil
      storage ets
      @topic [:missing_in_constant]
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      calculations do
        calculate :title_key, :string, expr(title)
      end
      actions do defaults [:create, :update] end
      pub_sub do
        module SparkDiagnostics.PubSub
        publish "🧭", :create, ["created", [:titel, :title_key, nil], :titel, :_pkey, :_tenant]
        publish_all :update, @topic
      end
    end
    """

    on_exit(fn ->
      :code.purge(SparkDiagnostics.PublicationTopics.Post)
      :code.delete(SparkDiagnostics.PublicationTopics.Post)
    end)

    assert [first, second, constant] = warnings = Diagnostics.check([{"topics.spark", source}])

    for warning <- warnings do
      assert warning.severity == :warning
      assert warning.message =~ "Unknown PubSub topic field"
    end

    lines = String.split(source, "\n")

    tokens =
      for warning <- [first, second, constant] do
        line = Enum.at(lines, warning.line - 1)
        utf16 = :unicode.characters_to_binary(line, :utf8, {:utf16, :little})
        range = binary_part(utf16, 2 * warning.column, 2 * (warning.end_column - warning.column))
        :unicode.characters_to_binary(range, {:utf16, :little})
      end

    assert tokens == [":titel", ":titel", "@topic"]
    assert first.line == second.line
    assert first.column < second.column
    assert constant.message =~ ":missing_in_constant"
  end

  test "PubSub exclusions warn on missing actions and actions of a different type" do
    source = """
    spark 1
    resource SparkDiagnostics.PublicationExclusions.Post do
      domain nil
      storage ets
      @skip [:another_typo]
      attributes do uuid_primary_key :id end
      actions do
        defaults [:create, :update, :destroy]
        update :archive
      end
      pub_sub do
        module SparkDiagnostics.PubSub
        publish_all :update, "updates", except: [:archive, :updat]
        publish_all "destroyed", :destroy, "deletes" do
          except [:create, :destroy, :destory]
        end
        publish_all :update, "other_updates", except: @skip
      end
    end
    """

    on_exit(fn ->
      :code.purge(SparkDiagnostics.PublicationExclusions.Post)
      :code.delete(SparkDiagnostics.PublicationExclusions.Post)
    end)

    observed =
      [{"exclusions.spark", source}]
      |> Diagnostics.check()
      |> Enum.sort_by(&{&1.line, &1.column})
      |> Enum.map(fn warning ->
        line = source |> String.split("\n") |> Enum.at(warning.line - 1)
        token = binary_part(line, warning.column, warning.end_column - warning.column)
        {token, warning.severity, warning.message}
      end)

    assert [
             {":updat", :warning, "Unknown PubSub exclusion :updat" <> _},
             {":create", :warning, "PubSub exclusion :create refers to a create action." <> _},
             {":destory", :warning, "Unknown PubSub exclusion :destory" <> _},
             {"@skip", :warning, "Unknown PubSub exclusion :another_typo" <> _}
           ] = observed
  end

  test "native warnings for missing read filter arguments point to the argument token" do
    source = """
    spark 1
    resource SparkDiagnostics.BadArgument do
      storage embedded
      attributes do
        attribute :label, :string
      end
      actions do
        read :broken do
          filter expr(label == arg("missing"))
        end
      end
    end
    """

    on_exit(fn ->
      :code.purge(SparkDiagnostics.BadArgument)
      :code.delete(SparkDiagnostics.BadArgument)
    end)

    assert [%{file: "verify.spark", severity: :warning, line: 9, message: message} = diagnostic] =
             Diagnostics.check([{"verify.spark", source}])

    assert message == "Undefined argument `missing` in action :broken."
    text = source |> String.split("\n") |> Enum.at(diagnostic.line - 1)

    assert binary_part(text, diagnostic.column, diagnostic.end_column - diagnostic.column) ==
             ~s|"missing"|
  end

  test "action argument warnings follow pipeline consumers and preserve direct argument ranges" do
    source = """
    spark 1
    resource SparkDiagnostics.FilterArguments.Post do
      domain SparkDiagnostics.FilterArguments
      storage ets
      ets do private? true end

      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end

      pipelines do
        pipeline :shared do
          prepare build(filter: expr(title == arg(:query)))
        end

        pipeline :unused do
          prepare build(filter: expr(title == arg(:unused)))
        end
      end

      actions do
        defaults [:read, create: [:title]]

        read :find do
          argument :query, :string
          pipe_through :shared
        end

        read :browse do
          argument :browse_only, :string
          pipe_through :shared, where: action_is(:find)
        end

        update :rename do
          require_atomic? false
          argument :new_title, :string
          change set_attribute(:title, arg("new_title"))
        end
      end
    end
    """

    file = "filter_arguments.spark"
    post = SparkDiagnostics.FilterArguments.Post

    on_exit(fn ->
      for module <- [post, SparkDiagnostics.FilterArguments] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [] = Diagnostics.check([{file, source}])

    wanted = Ash.create!(post, %{title: "Wanted"})
    Ash.create!(post, %{title: "Other"})

    assert [%{id: id}] = post |> Ash.Query.for_read(:find, %{query: "Wanted"}) |> Ash.read!()
    assert id == wanted.id
    assert length(Ash.read!(post, action: :browse)) == 2
    assert %{title: "Renamed"} = Ash.update!(wanted, %{new_title: "Renamed"}, action: :rename)

    invalid =
      source
      |> String.replace("arg(:query)", "arg(:browse_only)")
      |> String.replace(~s|arg("new_title")|, ~s|arg("newtitel")|)

    warnings = Diagnostics.check([{file, invalid}]) |> Enum.sort_by(& &1.line)

    assert Enum.map(warnings, fn warning ->
             text = invalid |> String.split("\n") |> Enum.at(warning.line - 1)
             token = binary_part(text, warning.column, warning.end_column - warning.column)
             {warning.severity, token, warning.message}
           end) == [
             {:warning, ":browse_only", "Undefined argument `browse_only` in action :find."},
             {:warning, ~s|"newtitel"|, "Undefined argument `newtitel` in action :rename."}
           ]
  end

  test "calculation templates reference calculation arguments instead of action inputs" do
    source = """
    spark 1
    resource SparkDiagnostics.CalculationArguments.Post do
      domain SparkDiagnostics.CalculationArguments
      storage ets
      ets do private? true end

      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end

      calculations do
        calculate :caption, :string, expr(arg(:prefix) <> title <> arg("suffix")) do
          argument :prefix, :string, default: "Post: "
          argument :suffix, :string, default: "!"
        end
      end

      actions do
        defaults [:read, create: [:title]]

        read :with_caption do
          argument :search, :string
          filter expr(title == arg(:search))
        end

        update :locked do
          require_atomic? false
          change arg(:title)
        end
      end
    end
    """

    file = "calculation_arguments.spark"
    resource = SparkDiagnostics.CalculationArguments.Post

    behaviors = [
      change: [
        arg: [
          implementation: Ash.Resource.Change.PreventChange,
          arguments: [field: [type: :atom, required: true]]
        ]
      ]
    ]

    on_exit(fn ->
      for module <- [resource, SparkDiagnostics.CalculationArguments] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [] = Diagnostics.check([{file, source}], behaviors: behaviors)
    Ash.create!(resource, %{title: "Spark"})

    assert [%{caption: "Read-Spark?"}] =
             resource
             |> Ash.Query.for_read(:with_caption, %{search: "Spark"})
             |> Ash.Query.load(caption: %{prefix: "Read-", suffix: "?"})
             |> Ash.read!()

    invalid =
      source
      |> String.replace("arg(:prefix)", "arg(:search)")
      |> String.replace(~s|arg("suffix")|, ~s|arg("sufix")|)

    warnings =
      Diagnostics.check([{file, invalid}], behaviors: behaviors)
      |> Enum.sort_by(&{&1.line, &1.column})

    assert Enum.map(warnings, fn warning ->
             text = invalid |> String.split("\n") |> Enum.at(warning.line - 1)
             token = binary_part(text, warning.column, warning.end_column - warning.column)
             {warning.severity, token, warning.message}
           end) == [
             {:warning, ":search", "Undefined argument `search` in calculation :caption."},
             {:warning, ~s|"sufix"|, "Undefined argument `sufix` in calculation :caption."}
           ]
  end

  test "positional expression arguments report incompatible declared and computed types" do
    source = """
    spark 1
    resource SparkDiagnostics.PositionalArguments.Post do
      domain SparkDiagnostics.PositionalArguments
      storage ets
      use_options primary_read_warning?: false

      attributes do
        uuid_primary_key :id
        attribute :title, :string
        attribute :points, :float
      end

      calculations do
        calculate :from_argument, :float, expr(round(points, arg(:precision))) do
          argument :precision, :string
        end
        calculate :from_result, :float, expr(round(points, string_downcase(title)))
        calculate :from_pipe, :float, expr(string_downcase(title) |> round(2))
        calculate :valid, :float, expr(round(points, string_length(title)))
        calculate :coercible_literal, :float, expr(round(points, "2"))
        calculate :rejoined, :string, expr(string_join(string_split(title, " "), "-"))
      end

      actions do
        read :matching do
          argument :precision, :string
          filter expr(round(points, arg.precision) > 1.0)
        end
      end
    end
    """

    lines = String.split(source, "\n")

    assert Enum.map(Diagnostics.check([{"positional.spark", source}]), fn issue ->
             assert issue.file == "positional.spark"
             assert issue.severity == :warning

             {binary_part(
                Enum.at(lines, issue.line - 1),
                issue.column,
                issue.end_column - issue.column
              ), issue.message}
           end) == [
             {"arg(:precision)", "Argument 2 to expression function `round` expects :integer."},
             {"string_downcase(title)",
              "Argument 2 to expression function `round` expects :integer."},
             {"string_downcase(title)",
              "Argument 1 to expression function `round` expects :float or :decimal or :integer."},
             {"arg.precision", "Argument 2 to expression function `round` expects :integer."}
           ]
  end

  test "invalid typed literals in expression calls underline the supplied argument" do
    source = """
    spark 1
    resource SparkDiagnostics.TypedLiteralArguments do
      storage embedded

      calculations do
        calculate :direct, :float, expr(round(date("2026-12-04"), 1))
        calculate :piped, :float, expr(date("2026-12-04") |> round(1))
        calculate :pinned, :float, expr(round(^date("2026-12-04"), 1))
        calculate :sigil, :float, expr(round(~D[2026-12-04], 1))
        calculate :valid, :float, expr(round(decimal("1.2"), 1))
      end
    end
    """

    lines = String.split(source, "\n")

    assert Enum.map(Diagnostics.check([{"typed_literals.spark", source}]), fn issue ->
             assert issue.severity == :error
             assert issue.message =~ "Could not cast function arguments for round/2"

             binary_part(
               Enum.at(lines, issue.line - 1),
               issue.column,
               issue.end_column - issue.column
             )
           end) == [
             ~s|date("2026-12-04")|,
             ~s|date("2026-12-04")|,
             ~s|^date("2026-12-04")|,
             "~D[2026-12-04]"
           ]
  end

  test "shared behavior expressions check arguments of each reachable action" do
    source = """
    spark 1
    resource SparkDiagnostics.SharedTypedArguments.Post do
      domain SparkDiagnostics.SharedTypedArguments
      storage ets
      use_options primary_read_warning?: false

      attributes do
        uuid_primary_key :id
        attribute :points, :integer
      end

      changes do
        change set_attribute(:points, expr(round(points, arg(:precision)))), on: [:update]
      end

      validations do
        validate check_expression(expr(round(points, arg(:validation_precision)))), on: [:update]
      end

      preparations do
        prepare build(filter: expr(round(points, arg(:read_precision)) > 0))
      end

      pipelines do
        pipeline :round_points do
          change set_attribute(:points, expr(round(points, arg.precision)))
        end
      end

      actions do
        update :publish do
          require_atomic? false
          argument :precision, :integer
          argument :validation_precision, :integer
          pipe_through :round_points
        end

        update :edit do
          require_atomic? false
          argument :precision, :string
          argument :validation_precision, :string
          pipe_through :round_points
        end

        read :search do
          argument :read_precision, :string
        end

        read :browse do
          argument :read_precision, :integer
        end
      end
    end
    """

    options = [
      behaviors: [
        validation: [
          check_expression: [
            implementation: CheckExpression,
            arguments: [expression: [type: :any, required: true]]
          ]
        ]
      ]
    ]

    warnings = fn document ->
      lines = String.split(document, "\n")

      for issue <-
            Enum.sort_by(
              Diagnostics.check([{"shared_argument_types.spark", document}], options),
              & &1.line
            ) do
        assert issue.file == "shared_argument_types.spark"
        assert issue.severity == :warning
        assert issue.message == "Argument 2 to expression function `round` expects :integer."
        binary_part(Enum.at(lines, issue.line - 1), issue.column, issue.end_column - issue.column)
      end
    end

    assert warnings.(source) == [
             "arg(:precision)",
             "arg(:validation_precision)",
             "arg(:read_precision)",
             "arg.precision"
           ]

    guarded =
      source
      |> String.replace(
        "change set_attribute(:points, expr(round(points, arg(:precision)))), on: [:update]",
        "change set_attribute(:points, expr(round(points, arg(:precision)))), on: [:update], where: [action_is(:publish)]"
      )
      |> String.replace("update :edit do", "update :edit do\n      skip_global_validations? true")
      |> String.replace(
        "prepare build(filter: expr(round(points, arg(:read_precision)) > 0))",
        "prepare build(filter: expr(round(points, arg(:read_precision)) > 0)), where: [action_is(:browse)]"
      )
      |> String.replace(
        "argument :validation_precision, :string\n      pipe_through :round_points",
        "argument :validation_precision, :string\n      pipe_through :round_points, where: [action_is(:publish)]"
      )

    assert warnings.(guarded) == []
  end
end
