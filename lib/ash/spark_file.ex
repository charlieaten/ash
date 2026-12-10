# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile do
  @moduledoc """
  Experimental source generator for the portable `.spark` resource syntax.

  The generator emits ordinary Elixir modules for the Ash compiler. It accepts
  version 1 documents containing resources with domain membership, attributes,
  relationships, identities, actions, policies, `storage ets`, `storage mnesia`,
  `storage simple`, and GraphQL sections.
  A resource's `domain MyApp.Blog` directive generates the domain if needed and
  registers non-embedded resources with it. An embedded resource can declare a
  domain for its actions and stays out of the domain's resource list. Use an
  explicit domain block to configure the generated domain. To refer to a domain
  managed by the host application, use `domain MyApp.Blog external` or
  `use_options do domain MyApp.Blog end`. When using these forms, register
  non-embedded resources in the host domain. Use `domain nil`, `domain none`, or
  `use_options do domain nil end` to declare a resource without a default
  domain.

  For example, put the following in `spark/post.spark`:

      spark 1

      resource MyApp.Blog.Post do
          domain MyApp.Blog
          storage ets

          attributes do
              uuid_primary_key :id
              attribute :title, :string, public?: true, allow_nil?: false
          end

          actions do
              read :list
              create :publish do
                  accept [:title]
              end
          end
      end

  Run `mix ash.spark.generate --output lib/generated/blog.ex spark/post.spark`
  followed by `mix compile`. The task owns the generated file. To regenerate
  automatically as part of `mix compile`, add
  `compilers: [:ash_spark] ++ Mix.compilers()` to your project options. See
  `Mix.Tasks.Compile.AshSpark` for source and output paths. Configure `MyApp.Blog` in your application's
  `:ash_domains` as you would for an Elixir-authored domain. To use a domain
  that is already defined in Elixir, declare `domain MyApp.Blog external` in
  the resource and register it with the existing domain if it is non-embedded.

  In a Spark file, the active DSL schema gives declaration names their meaning.
  Ash supplies resource, domain, action, and attribute schemas to this compiler.
  Other DSL hosts can give the same syntax a different meaning.

  To use an extension such as AshGraphql, install the dependency and register
  the providers in the application's Mix configuration:

      config :ash, :spark_file_extensions,
        resource: [AshGraphql.Resource],
        domain: [AshGraphql.Domain]

  The resource's `graphql` block then accepts native declarations such as
  `type :post`. In a domain, use the native argument order
  `get MyApp.Blog.Post, :post, :read`.

  To use `postgres do`, register `AshPostgres.DataLayer` under `:resource`
  in the same configuration. Spark recognizes it as a data layer from its
  declared Ash behavior. The section accepts the native AshPostgres
  declarations for the table, repo, references, and indexes.

  Write core Ash sections directly in a resource or domain. Follow the usual
  Ash DSL layout: call declarations without parentheses, keep parentheses on
  helpers used as values, and use `do` and `end` for blocks. Zero-argument
  helpers such as `timestamps()` keep their parentheses. Registered libraries
  and active extensions follow the same layout for their DSL declarations.

      actions do
          create :publish do
              accept [:title]
              validate present(:title)
              change set_attribute(:status, :published)
          end
      end
      calculations do
          calculate :published, :boolean, expr(status == :published)
      end

  Action declarations use the same bare layout. A generic action can spell
  its optional return type before the options, as in
  `action :preview, :string, public?: false`. Keep options such as
  `accept [:title]` and `primary? true` within a block when there is one.

  Write entity names and type aliases as atoms, as in `attribute :title, :string`.
  Ash expressions use bare field references, as in `expr(title)`.
  Write attributes with comma-separated options on the declaration or put
  the options inside its block.

      attribute :title, :string, public?: true

      attribute :summary, :string do
          public? true
          allow_nil? false
      end

  Action and calculation arguments use the same declaration layout. For example,
  `argument :limit, :integer, default: 10` adds a default. Options can also
  go inside an `argument :limit, :integer do` block. Read the value using
  `^arg(:limit)` in an Ash expression.

  Relationships use the same layout. For example, write
  `belongs_to :author, MyApp.User, allow_nil?: false` or put the options
  inside a `belongs_to :author, MyApp.User do` block.

  Use `:do` and `:end` to pass those words as symbols. Map literals use
  `%{...}`. A space before an opening parenthesis starts a tuple value, as in
  `change (MyApp.Change, [])`.
  The optional `dsl do ... end` wrapper can include resource directives such
  as `domain` and `storage`. Use `__MODULE__`
  for the enclosing module in a declaration, for example
  `belongs_to :parent, __MODULE__`. A relative reference such as
  `belongs_to :detail, __MODULE__.Detail` resolves against the enclosing
  declaration. Field and action names can use Unicode, for
  example `attribute :café, :string` and `filter expr(café == "open")`.
  Unquoted names use Unicode NFC normalization, following Elixir.

  Use `alias MyApp.Blog.Comment`, `alias MyApp.Blog.Comment, as: PostComment`,
  or `alias MyApp.Blog.{Comment, Post}` to shorten module references. An alias
  at file level applies to subsequent declarations in that file. An alias
  directly inside a module declaration applies to the rest of that declaration.
  Module completion offers the aliases in scope for the expected resource,
  domain, or type.
  Use `Elixir.Ash.Expr.expr` to start from the
  root namespace when a local alias uses the same module name.

  Aliases also work in expression blocks and pinned helpers. For example,
  after `alias Ash.Expr, as: E`, write `filter E.expr do ... end` and
  `^E.arg(:search)`.

  Define a static module attribute directly inside a declaration, such as
  `@limit 10` or `@title_constraints [max_length: @limit]`. Later declarations
  in the same module can use those values, such as
  `attribute :title, :string, constraints: @title_constraints` or
  `expr(@limit - string_length(title))`. Static module attributes also work
  inside literal constructors and template helpers such as `^arg(@lookup_key)`.
  A later assignment applies to subsequent references in that module.

  Values include strings, numbers, booleans, symbols, module references, lists,
  tuples, and maps. Double-quoted strings and symbols accept Elixir escapes such
  as `\\x41`, `\\u{1F600}`, and `\\s`, as well as JSON escape sequences. A string
  can span lines. A backslash immediately before a line break joins the lines.
  For word lists, `~w(title body)a` gives symbols and
  `~w[title body]` gives strings. Word lists can span lines and use Elixir's
  sigil delimiters. The optional `s`, `a`, and `c` modifiers produce strings,
  symbols, and lists of character code points. Use `~s` and `~S` for static
  strings and `~c` and `~C` for static charlists. Native single-quoted
  charlists such as `'abc'` and single-quoted heredocs also work. Uppercase sigils preserve
  backslashes and interpolation markers as text. A heredoc such as `~s\"\"\"`
  follows Elixir's indentation rules. An opening `\"""` followed by a newline
  also uses Elixir's static heredoc rules, including indentation and escapes.
  Start the closing delimiter on a new line. Start text on the same line as
  `\"""` to preserve every character between the delimiters verbatim.
  Inline options use `name: value`. Continue
  a declaration on the next line after a comma. An identifier path can continue after a dot
  at the end of a line. An opening `do` can follow its
  declaration on a new line. Ash validates the
  generated configuration and provides its usual defaults. Resources and domains
  support `use_options` as a block or inline. For example,
  `use_options domain: nil, primary_read_warning?: false` sets two resource
  options. Embedded resources can omit the domain with
  `storage embedded`, `use_options do data_layer embedded end`, or a
  resource fragment that sets `data_layer: embedded`. Use
  `storage simple` for the data layer that reads supplied records in memory.
  Typed structs,
  signal modules, and Reactors have top-level declarations with the same
  schema-driven syntax. Reactors can compose another Reactor declared later in
  the same batch of Spark files.

  Declarative Ash types can also be named and reused by multiple resources:

      enum MyApp.Status do
          values [draft, published: [label: "Published"]]
      end

      new_type MyApp.Title do
          subtype_of :string
          constraints [min_length: 3]
      end

  Named types can also put options on the declaration, for example
  `new_type MyApp.Title subtype_of: :string, constraints: [min_length: 3]`.
  When a named type uses a block, put all its options inside the block.

  Use `{:array, :element_type}` or `(array, element_type)` for an array.
  Tuples can use braces, as in `default {:draft}`, `default: {"draft", 1}`,
  and `change {MyApp.Change, []}`. Use `default({})` for an empty tuple.
  Resource, domain, fragment, and DSL section blocks use `do` and `end`.
  Tuple values can also use parentheses. In an expression, `(value)` groups
  the value, while `(value,)` and `{value}` are single-element tuples.
  An array of named tuple fields can declare constraints and a literal default.

      attribute :checkpoints, {:array, :tuple},
          constraints: [items: [fields: [label: [type: string], votes: [type: integer]]]],
          default: [{"draft", 1}]

  Resources can use these names as attribute, argument, or calculation types.
  Generated embedded resources can also be used as types, regardless of
  declaration order.
  The generator orders declared types before consumers and supports lazy
  initialization for recursive new types.

  `use_options do extensions [MyApp.Extension] end` makes the
  declared extension's sections available, including when the options block
  appears after the section.

  Put named sections and their options inside a `do … end` block,
  for example `ets do private? true end`. Entity declarations can use
  inline keyword options, such as `attribute :title, :string, public?: true`.

  Configure ordinary reads with Ash's action DSL and built-in preparations.
  Aggregate queries can use declarative options such as
  `query: [filter: expr(visible?), sort: [title: :asc]]`. Use a calculation's
  `load` option for ordinary fields and relationships.

  When a calculation needs a programmatically constructed query, bind a
  reusable host calculation that implements Ash's `load/3` callback. The
  Spark declaration can pass static options to that implementation:

      calculate :original_bodies, {:array, :string},
        {implementation(historical_bodies), as_of: ~U[2020-01-01 00:00:00Z]}

  A read that needs custom query setup can reference a host preparation:

      read :visible do
        prepare implementation(configure_visibility)
      end

  Typed literals are available in options and expressions. For example:

      attribute :amount, :decimal, default: decimal("10.10")
      calculate :adjusted_amount, :decimal, expr(amount + ^decimal("0.0816"))
      attribute :expires, :date, default: date("2026-12-04")
      attribute :delay, :duration, default: duration(day: 1, microsecond: {1000, 6})
      calculate :tomorrow, :date, expr(expires + duration(day: 1))

  Write decimals with exact strings, such as `decimal("0.25")`. When the
  host supports decimal parse limits, `decimal("10.10", max_digits: 4)`
  applies an explicit limit. Use integer milliseconds for timeouts, for
  example `timeout 30000`. Computed values can come from named host
  implementations.

  The sigils `~D[2026-12-04]`, `~T[08:30:00]`,
  `~N[2026-12-04 08:30:00]`, and `~U[2026-12-04 08:30:00Z]` use the ISO
  calendar and support Elixir delimiters such as `~D"2026-12-04"` and
  `~T<08:30:00>`. An explicit `Calendar.ISO` suffix is optional. The `~U`
  sigil requires a zero UTC offset, while
  `utc_datetime("2026-12-04T11:30:00+03:00")` converts the offset to UTC.

  Other constructors include `time`, `naive_datetime`, `utc_datetime`,
  `ci_string`, `regex`, `bytes`, and `range`. Case-insensitive strings can use
  `~i"Draft"` or `~i|Draft|`, including multiline sigils. Add `l` or `u` to
  convert the text to lowercase or uppercase. The constructor accepts the same
  casing, as in `ci_string("Draft", :lower)`.
  Static regex sigils accept Elixir's delimiters and modifiers, for example
  `~r/^draft/i` and `~r"^/posts/[^/]+$"`. Escape the closing delimiter
  or choose a delimiter that does not appear in the pattern.
  The raw `~R` form preserves backslashes and interpolation markers as pattern
  text. Use `regex("^draft$", "i")` for a portable pattern and flags string.
  Write a struct literal as
  `%MyApp.Tag{name: "featured"}` or `struct(MyApp.Tag, %{name: "featured"})`.
  Underscores can separate digits in numeric literals, as in `1_000_000`.
  Integers can also use `0b`, `0o`, and `0x` prefixes for binary, octal, and
  hexadecimal. Use `bytes(0, 0xFF, 65)` or `<<0, 0xFF, "A">>` for binary data.
  Static bitstring segments can use Elixir's type, width, and endianness
  specifiers, for example `<<0x1234::little-16, 1::1>>`. Segment values must
  be literal numbers, strings, or nested bitstrings. Character literals such as
  `?A`, `?名`, and `?\\n` evaluate to integer Unicode code points. They can
  be used in defaults, expressions, and segments such as `<<?A, ?名::utf8>>`.
  Integer ranges use `1..5` or `1..9//2`. A descending range such as `3..1`
  defaults to a step of -1. Inside an Ash expression, pin a
  range used as a value, for example `expr(points in ^(1..9//2))`.
  `range(date("2026-12-01"), date("2026-12-04"), bounds: "[]")` gives an
  inclusive date range. Ranges default to `"[)"` bounds, accept `nil` for an
  unbounded endpoint, and use `range(:empty)` for an empty range.
  Use `range(:start, :end)` in a range default to use the lower and upper
  limits supplied by the Ash type constraints.
  Timestamps use
  ISO 8601 strings, with an explicit offset for `utc_datetime`. Quote a
  decimal to keep its exact precision. In maps, use `"external-id" => value`
  for a string key. Quoted keyword keys such as `"external-id": value`
  and `'external-id': value` are symbols in maps and keyword lists.
  Use `:"external-id" => value` for an explicit symbol key. A symbol can
  also precede the colon, as in `:"external-id": value`.
  A tuple can end in keyword options, as in
  `{MyApp.Change, enabled?: true}`, which passes the module and its options list.

  Share declarations through a Spark fragment for a resource, domain, signal
  module, typed struct, or Reactor. Attach it to a host of the same kind using
  `use_options do fragments [MyApp.SharedFields] end`. Attached
  fragments also make their extensions available to the host's sections.
  You can attach fragments across multiple `fragments` options. A fragment can
  also attach fragments of the same kind. The generator includes each
  attachment once in declaration order and expands nested attachments as it
  encounters them. Fragments from a separate
  generation batch and Elixir-authored fragments must be compiled before
  generating their consumers.

      fragment MyApp.SharedFields for resource do
          attributes do
              attribute :status, :atom, default: :draft
          end
      end

  In aggregate declarations, `join_filter` declarations, and relationship
  `through` options, write multi-step paths as lists of atoms, for example
  `through [:post_tags, :tag]`. Ash expressions can follow relationships
  with dotted field references such as `expr(author.name)`.

  Use `calc(expression, type: type)` for an Ash expression calculation in a
  sort, including relationship references. For example, a read action can use
  `prepare build(sort: [(calc(author.name, type: string), :asc)])`.
  Native `Ash.Sort.expr_sort(author.name, :string)` also works. Omit its second
  argument to infer the type, or pass a pair such as `{:string, [trim?: false]}`
  to set type constraints.

  Ash's `where(left, right)` and `or_where(left, right)` helpers also accept
  expressions directly in a filter declaration. The `Ash.Expr.` prefix is
  accepted on these helpers, `expr`, `calc`, and the Ash template calls
  supported in Spark expressions.

  Expressions follow Ash's operator precedence and support function pipelines
  such as `expr(title |> string_downcase())` and conditional branches such as
  `expr(cond(points >= 10 => "high", true => "low"))`. Conditionals can also
  use blocks:

      calculate :band, :string, expr(cond do
          points >= 10 -> "high"
          true -> "low"
      end)

  Use `if(condition) do value else other_value end` or
  `if condition, do: value, else: other_value` for a two-way branch. Omit
  `else` to return `nil` when the condition is false.

  Use `^42`, `^[:draft, :published]`, or `^%{enabled: true}` to pin a static
  value. Named host implementations can supply values with `^implementation(name)`.
  Inline aggregates can configure a query declaratively, as in
  `count(comments, query: [filter: expr(approved?)])`.
  The caret is optional for Ash template calls such as `ref(:field)`,
  `^actor(:id)`, and `^arg(:name)`. A relationship path can use template
  helpers, as in `^ref([arg(:relationship)], :title)`.
  Use `upsert_conflict(:title)` to read the
  incoming value during an upsert. Use `actor("state")` for a string key, or
  use paths such as `context([:visibility, "preferred-title"])`. Actor and
  context paths accept static map keys such as the integer in
  `context([:scores, 42])`.
  Use `arg("name")` in an action filter or policy to read an action argument.
  In a calculation, `arg("name")` reads a calculation argument. A resource
  `base_filter` applies before a read action is selected.
  For staged atomic changes, `atomic_ref(:field)` reads the value produced
  by an earlier change in the same action.
  To call an Ash expression whose name overlaps a Spark literal constructor,
  pass the name as a symbol, as in `expr(call(:range, factor: 2))`.
  Quote a symbol to call a calculation with punctuation in its name, for
  example `expr(call(:"review-count", factor: 2))`.
  In a pipeline, `value |> call(:type, :string)` passes `value` as the
  first argument to `type`.
  Within `expr(...)`, write bracket access as `metadata[:account]["id"]`.
  Ash combines the keys into a single path. An action argument can supply
  one key in a path list, as in `metadata[[:account, ^arg(:key)]]`, or the
  entire path, as in `metadata[^arg(:path)]`.
  Bracket access and the two words of `not in` can span lines, including
  across comments.
  In filters and calculation declarations, the body can follow `expr`
  directly, as in `filter expr points > 5`. The `expr do: expression`,
  `expr(do: expression)`, and `expr do … end` forms accept a single expression body, including in nested aggregate query options such as
  `count(MyApp.Comment, query: [filter: expr do visible? end])`.
  Inside an Ash expression, use an interpolated string such as
  `expr("Score \#{points}")`. Spark also accepts `expr(f"Score \#{points}")`.
  Double-quoted heredocs also support interpolation and trim indentation
  relative to the closing delimiter. All three forms cast expression results
  to strings and concatenate them with the surrounding text. Use `\\\#{` for a literal opening delimiter inside an
  expression. Ordinary quoted strings in DSL descriptions preserve the delimiter
  as text.
  Use `implementation(name)` wherever an Ash declaration takes a custom
  function. For example, bind `generate_uuid` in the host and use
  `default implementation(generate_uuid)` in the resource.

  A backend can bind named code for a lazy value or a fragment through
  `lazy(implementation(clock))` and `fragment(implementation(format), title)`.
  A resolved binding can also supply a value inside a pinned collection or
  module attribute, such as `^%{limit: implementation(search_limit)}`. Literal
  constructors also accept resolved scalar bindings of the expected type.
  Use binding values as arguments in a native lazy MFA, for example
  `lazy({Date, :add, [~D[2026-12-04], implementation(grace_days)]})`.

  Bind an implementation name to a module or a named callable in the Elixir
  application with `config :ash, :spark_file_bindings, %{"stamp_post" => MyApp.StampPost}`.
  For example, a binding to `&MyApp.PostDefaults.title/0` can serve as an
  attribute default through `default: implementation(post_title)`.
  A manual relationship can use a bound module with options through
  `manual (implementation("posts:priority-tags"), [max_position: 1])`
  or a bound two-argument callback through
  `manual implementation("posts:first-two-tags")`.
  Manual actions and generic action runners also accept named bindings.
  For example, `manual implementation(fetch_records)` can bind a manual read
  callback of arity three, and `run implementation(greet)` can bind a generic
  action callback of arity two.
  Binding names can also use symbol spelling, as in `implementation(:post_title)`.
  Quote names that contain punctuation, for example `implementation("posts:stamp")`.
  A lifecycle hook such as `change before_action(implementation("posts:format"))`
  expects a remote function capture with the arity required by that hook.
  Built-in changes, preparations, validations, calculations, policy checks,
  and Reactor action implementations accept qualified names such as
  `Ash.Resource.Validation.Builtins.present(:title)` and lexical aliases for
  their modules.
  The name can be bound differently in
  another host. For example, an Elixir binding for `format` can be a capture
  such as `&MyApp.Format.title/1` or an MFA such as
  `{MyApp.Format, :title, [locale]}`. An MFA supplies its bound arguments
  before the arguments from the fragment expression. Inline functions and
  arbitrary Elixir code are outside the file syntax.

  To make an installed Spark extension available to all resources or domains,
  register it once in the application:

      config :ash, :spark_file_extensions, resource: [MyApp.Search]

  A resource or resource fragment enables the extension by using a section
  it owns or an entity it patches into an existing section. A registered
  extension that implements a native Ash data layer, authorizer, or notifier
  is activated in that role. A declaration that selects an extension can also
  resolve another declaration with multiple possible providers, regardless of
  their order in the file. Domain fragments use the corresponding domain
  registration. In Elixir, these modules must
  already be compiled when the generator runs.

  An application can register experimental section emitters through
  `config :ash, :spark_file_sections, %{{:resource, "search"} => {MyApp.Search, :emit}}`.
  The emitter receives the parsed section node and returns
  `{ash_extension_module, quoted_section}`. Extensions still define their
  Ash configuration and behavior through their normal Spark DSL modules.
  """

  alias Ash.SparkFile.{Behaviors, Declarations, Parser, Signals, Types}
  alias Ash.SparkFile.Parser.Node

  @header "# Generated by mix ash.spark.generate from .spark files.\n"
  @storage %{
    "ets" => Ash.DataLayer.Ets,
    "mnesia" => Ash.DataLayer.Mnesia,
    "simple" => Ash.DataLayer.Simple,
    "embedded" => :embedded
  }
  @other_declarations %{
    "typed_struct" => {:typed_struct, Ash.TypedStruct},
    "signals" => {:signals, Ash.Signals},
    "reactor" => {:reactor, Ash.Reactor}
  }
  @type_declarations %{
    "enum" =>
      {Ash.Type.Enum, :values,
       [values: [type: :list, doc: "Enum values and their labels or descriptions."]]},
    "new_type" =>
      {Ash.Type.NewType, :subtype_of,
       [
         subtype_of: [type: :ash_type, doc: "The Ash type to specialize."],
         constraints: [type: :keyword_list, doc: "Constraints applied to the underlying type."],
         lazy_init?: [type: :boolean, doc: "Initialize the underlying type at runtime."]
       ]}
  }
  @fragment_hosts %{
    "resource" => {:resource, Ash.Resource},
    "domain" => {:domain, Ash.Domain},
    "signals" => {:signals, Ash.Signals},
    "typed_struct" => {:typed_struct, Ash.TypedStruct},
    "reactor" => {:reactor, Reactor}
  }

  @doc false
  def storage_names, do: Map.keys(@storage)

  @doc false
  def storage_data_layer({:symbol, storage}), do: storage_data_layer(storage)
  def storage_data_layer(storage), do: Map.fetch(@storage, storage)

  @doc false
  def type_option_schema(name) do
    case @type_declarations[name] do
      {_, _, schema} -> schema
      nil -> []
    end
  end

  @doc "Generates Elixir source from a list of `{filename, contents}` pairs."
  def compile!(sources, opts \\ []) do
    sources
    |> Enum.flat_map(&parse_source!/1)
    |> compile_source!(opts)
  rescue
    error in Parser.Error -> reraise Parser.Error.to_compile_error(error), __STACKTRACE__
  end

  @doc false
  def compile_with_diagnostics(sources, opts) do
    case parse_sources(sources) do
      {declarations, []} -> {:ok, compile_source!(declarations, opts)}
      {_declarations, diagnostics} -> {:invalid, sort_diagnostics(diagnostics)}
    end
  rescue
    error in [Parser.Error, CompileError] -> {:invalid, [compile_error_diagnostic(error)]}
  end

  @doc false
  def compile_with_locations!(sources, opts \\ []) do
    {declarations, parser_diagnostics} = parse_sources(sources, true)

    {declarations, duplicate_errors} =
      unique_declarations(declarations, &declaration_module!/1, "module")

    header_diagnostics = parser_diagnostics ++ duplicate_errors

    try do
      opts =
        opts
        |> Keyword.put(:check_declarations?, true)
        |> Keyword.put(
          :partially_parsed_modules,
          modules_in_invalid_files(sources, header_diagnostics)
        )

      {modules, module_diagnostics} = compile_modules!(declarations, opts)

      render_diagnostics(
        modules,
        header_diagnostics ++ module_diagnostics,
        opts[:recover_native_checks?] && sources,
        opts[:failed_native_modules] || MapSet.new()
      )
    rescue
      error in [Parser.Error, CompileError] ->
        {:invalid, sort_diagnostics([compile_error_diagnostic(error) | header_diagnostics])}
    end
  end

  defp modules_in_invalid_files(_sources, []), do: MapSet.new()

  defp modules_in_invalid_files(sources, diagnostics) do
    invalid_files = MapSet.new(diagnostics, & &1.file)

    for {file, text} <- sources,
        MapSet.member?(invalid_files, file),
        module <- Parser.diagnostic_module_names(text),
        into: MapSet.new(),
        do: module
  end

  defp parse_sources(sources, recover_declarations? \\ false) do
    Enum.flat_map_reduce(sources, [], fn source, diagnostics ->
      try do
        if recover_declarations? do
          {file, text} = source
          {nodes, parser_errors} = Parser.parse_recovering(file, text)
          diagnostics = Enum.map(parser_errors, &compile_error_diagnostic/1) ++ diagnostics

          {declarations, errors} =
            file
            |> source_declarations!(nodes)
            |> Enum.flat_map_reduce([], &check_root_declaration/2)

          {declarations, errors ++ diagnostics}
        else
          {parse_source!(source), diagnostics}
        end
      rescue
        error in [Parser.Error, CompileError] ->
          {[], [compile_error_diagnostic(error) | diagnostics]}
      end
    end)
  end

  defp check_root_declaration(node, diagnostics) do
    validate_root_style!(node)
    declaration_module!(node)
    {[node], diagnostics}
  rescue
    error in [Parser.Error, CompileError] ->
      {[], [compile_error_diagnostic(error, node) | diagnostics]}
  end

  defp render_source(modules) do
    @header <>
      Enum.map_join(modules, "\n\n", fn {_node, form} -> render_form(form) end) <> "\n"
  end

  defp compile_source!(declarations, opts) do
    {modules, []} = compile_modules!(declarations, Keyword.put(opts, :check_declarations?, false))
    render_source(modules)
  end

  @doc false
  def compile_error_diagnostic(error) do
    diagnostic = %{
      file: error.file,
      line: error.line,
      severity: :error,
      message: error.description
    }

    case error do
      %Parser.Error{column: column, end_column: end_column} when is_integer(column) ->
        Map.merge(diagnostic, %{column: column, end_column: end_column})

      _ ->
        diagnostic
    end
  end

  @doc false
  def compile_error_diagnostic(error, node) do
    Map.merge(
      %{column: node.column, end_column: node.end_column},
      compile_error_diagnostic(error)
    )
  end

  defp render_diagnostics(modules, parser_diagnostics, recovery_sources, failed_modules) do
    schema_diagnostics =
      Enum.flat_map(modules, fn {_node, form} ->
        {_, diagnostics} =
          Macro.prewalk(form, [], fn
            {_, meta, _} = ast, diagnostics when is_list(meta) ->
              {ast, Keyword.get(meta, :spark_diagnostics, []) ++ diagnostics}

            ast, diagnostics ->
              {ast, diagnostics}
          end)

        diagnostics
      end)

    diagnostics = Enum.uniq(parser_diagnostics ++ schema_diagnostics)

    cond do
      diagnostics == [] && MapSet.size(failed_modules) == 0 ->
        render_with_locations(modules)

      recovery_sources ->
        diagnostics = sort_diagnostics(diagnostics)

        case independent_modules(modules, recovery_sources, diagnostics, failed_modules) do
          [] ->
            {:invalid, diagnostics}

          independent ->
            {source, locations} = render_with_locations(independent)
            {:partial, source, locations, diagnostics}
        end

      true ->
        {:invalid, sort_diagnostics(diagnostics)}
    end
  end

  defp independent_modules(modules, sources, diagnostics, failed_modules) do
    blocked_files = MapSet.new(diagnostics, & &1.file)

    {blocked, candidates} =
      Enum.split_with(modules, fn {node, {:defmodule, meta, [module, _]}} ->
        MapSet.member?(failed_modules, inspect(module)) ||
          (!meta[:spark_inferred_domain_sources] && MapSet.member?(blocked_files, node.file))
      end)

    # The failing declaration may be absent from the generated source altogether.
    # Include names from its original header to avoid secondary errors from
    # references to an edited module that didn't make it through parsing.
    unavailable =
      MapSet.union(module_names(blocked), modules_in_invalid_files(sources, diagnostics))

    owner_by_type = generated_signal_type_owners(Enum.map(modules, &elem(&1, 0)))
    project = MapSet.union(module_names(modules), unavailable)

    candidates
    |> Enum.map(fn {node, {:defmodule, _, [name, _]} = form} ->
      dependencies = diagnostic_dependencies(form, name, project, owner_by_type)
      {{node, form}, name, dependencies}
    end)
    |> exclude_dependents(unavailable)
  end

  defp diagnostic_dependencies(form, name, project, owner_by_type) do
    # The ordering graph omits relationships and other runtime references.
    # Native verifiers can depend on those modules too.
    {_, dependencies} =
      Macro.prewalk(form, MapSet.new(), fn
        {_, meta, _} = value, dependencies when is_list(meta) ->
          if meta[:spark_inferred_resource] || meta[:spark_module_guard],
            do: {nil, dependencies},
            else: {value, dependencies}

        value, dependencies when is_atom(value) ->
          owner = Map.get(owner_by_type, value, value)

          if owner != name && MapSet.member?(project, owner) do
            {value, MapSet.put(dependencies, owner)}
          else
            {value, dependencies}
          end

        value, dependencies ->
          {value, dependencies}
      end)

    dependencies
  end

  defp exclude_dependents(candidates, unavailable) do
    {eligible, excluded} =
      Enum.split_with(candidates, fn {{node, {:defmodule, meta, _}}, _, dependencies} ->
        MapSet.disjoint?(dependencies, unavailable) &&
          diagnostic_domain_source(node, meta[:spark_inferred_domain_sources], unavailable) != nil
      end)

    case excluded do
      [] ->
        Enum.map(eligible, fn {{node, {:defmodule, meta, _} = form}, _, _} ->
          node = diagnostic_domain_source(node, meta[:spark_inferred_domain_sources], unavailable)
          {node, prune_inferred_registrations(form, unavailable)}
        end)

      _ ->
        unavailable = Enum.reduce(excluded, unavailable, &MapSet.put(&2, elem(&1, 1)))
        exclude_dependents(eligible, unavailable)
    end
  end

  defp diagnostic_domain_source(node, nil, _unavailable), do: node

  defp diagnostic_domain_source(_node, sources, unavailable) do
    Enum.find_value(sources, fn {resource, node} ->
      if !MapSet.member?(unavailable, resource), do: node
    end)
  end

  defp prune_inferred_registrations(form, unavailable) do
    Macro.prewalk(form, fn
      {:resources, meta, [[do: {:__block__, block_meta, entries}]]} ->
        entries =
          Enum.reject(entries, fn
            {_, entry_meta, _} when is_list(entry_meta) ->
              MapSet.member?(unavailable, entry_meta[:spark_inferred_resource])

            _ ->
              false
          end)

        {:resources, meta, [[do: {:__block__, block_meta, entries}]]}

      value ->
        value
    end)
  end

  defp sort_diagnostics(diagnostics),
    do: Enum.sort_by(diagnostics, &{&1.file, &1.line, Map.get(&1, :column, 0)})

  defp render_with_locations(modules) do
    {forms, {_next_line, locations}} =
      Enum.map_reduce(modules, {2, []}, fn {node, form}, {first, locations} ->
        source = render_form(form)
        size = length(:binary.matches(source, "\n")) + 1
        parsed = Code.string_to_quoted!(source, line: first, token_metadata: true)
        {:defmodule, metadata, [module, _]} = form

        location = %{
          first: first,
          last: first + size - 1,
          file: node.file,
          line: node.line,
          column: node.column,
          end_column: node.end_column
        }

        entries = entry_locations(form, parsed, node.file)
        policy_scope = policy_scope(node, module, form)

        fragments =
          case policy_scope do
            {:resource, _, fragments, _} -> fragments
            _ -> []
          end

        {source,
         {first + size + 1,
          [
            %{
              location: location,
              module: inspect(module),
              definition: node.name,
              domain_range: Keyword.get(metadata, :spark_domain_range),
              reactor_fragments: reactor_fragment_names(node, form),
              fragments: Enum.map(fragments, &inspect/1),
              fragment_attachments: Keyword.get(metadata, :spark_fragment_attachments, []),
              entries: entries,
              signal_locations: Ash.SparkFile.Signals.source_locations(node),
              expression_scope:
                Ash.SparkFile.ExpressionDiagnostics.scope(node, module, fragments),
              policy_scope: policy_scope
            }
            | locations
          ]}}
      end)

    {@header <> Enum.join(forms, "\n\n") <> "\n", Enum.reverse(locations)}
  end

  defp reactor_fragment_names(%Node{name: "reactor"}, {:defmodule, _, arguments}) do
    case block_entries(arguments) do
      [{:use, _, [Ash.Reactor, options]} | _] ->
        Enum.map(List.wrap(options[:fragments]), &inspect/1)

      _ ->
        []
    end
  end

  defp reactor_fragment_names(_node, _form), do: []

  defp policy_scope(%Node{name: "resource"} = node, module, {:defmodule, _, arguments}) do
    [{:use, _, [Ash.Resource, options]} | _] = block_entries(arguments)

    {:resource, module, options[:fragments] || [],
     Ash.SparkFile.PolicyDiagnostics.references(node)}
  end

  defp policy_scope(%Node{name: "domain"} = node, module, {:defmodule, _, arguments}) do
    [{:use, _, [_host | opts]} | _] = block_entries(arguments)
    options = List.first(opts) || []
    {:domain, module, options[:fragments] || [], Ash.SparkFile.PolicyDiagnostics.references(node)}
  end

  defp policy_scope(%Node{name: "fragment", arguments: [_, _, host]} = node, module, _form)
       when host in ["resource", "domain"],
       do: {:fragment, module, Ash.SparkFile.PolicyDiagnostics.references(node)}

  defp policy_scope(_node, _module, _form), do: nil

  defp entry_locations(original, generated, file),
    do: entry_locations(original, generated, file, nil)

  defp entry_locations(
         {name, original_meta, original_args},
         {name, generated_meta, generated_args},
         file,
         parent
       ) do
    scope = {name, generated_meta[:line]}

    children =
      original_args
      |> block_entries()
      |> Enum.zip(block_entries(generated_args))
      |> Enum.flat_map(fn {original, generated} ->
        entry_locations(original, generated, file, scope)
      end)

    case original_meta[:spark_range] do
      nil ->
        children

      {line, column, end_column} ->
        first = generated_meta[:line]
        last = generated_meta[:end][:line] || generated_meta[:closing][:line] || first

        location = %{
          first: first,
          last: last,
          name: Atom.to_string(name),
          scope: scope,
          parent: parent,
          declaration_name: List.first(original_args),
          reactor_reference_tokens: original_meta[:spark_reactor_reference_tokens] || [],
          reactor_step: reactor_step_location(name, original_args, parent),
          file: file,
          line: line,
          column: column,
          end_column: end_column,
          option_locations: original_meta[:spark_option_locations] || [],
          pagination_option_ranges: original_meta[:spark_pagination_option_ranges] || %{},
          completion_aliases: original_meta[:spark_completion_aliases] || %{},
          lexical_module: original_meta[:spark_lexical_module],
          constraint_locations: original_meta[:spark_constraint_locations] || [],
          constraint_value_ranges: original_meta[:spark_constraint_value_ranges] || %{},
          constraint_values: original_meta[:spark_constraint_values] || %{},
          argument_tokens: original_meta[:spark_argument_tokens] || [],
          interface_argument_tokens: original_meta[:spark_interface_argument_tokens] || %{},
          default_action_tokens: original_meta[:spark_default_action_tokens] || %{},
          pipeline_reference_tokens: original_meta[:spark_pipeline_references] || [],
          expression_call_tokens: original_meta[:spark_expression_calls] || [],
          expression_input_tokens: original_meta[:spark_expression_inputs] || [],
          expression_argument_calls: original_meta[:spark_expression_argument_calls] || [],
          sort_input_string_tokens: original_meta[:spark_sort_input_strings] || [],
          expression_reference_tokens: original_meta[:spark_expression_references] || [],
          validation_action_tokens: original_meta[:spark_validation_action_tokens] || [],
          validation_field_ranges: original_meta[:spark_validation_field_ranges] || [],
          concat_argument_tokens: original_meta[:spark_concat_argument_tokens] || [],
          argument_reference_tokens: original_meta[:spark_argument_references] || [],
          managed_relationship_tokens: original_meta[:spark_managed_relationship] || %{},
          relationship_read_inputs: original_meta[:spark_relationship_read_inputs] || %{},
          change_target: original_meta[:spark_change_target],
          signal_mapping_tokens: original_meta[:spark_signal_mappings] || %{},
          publication_action_token: original_meta[:spark_publication_action],
          publication_tokens: original_meta[:spark_publication_tokens] || %{}
        }

        children ++ [location]
    end
  end

  defp entry_locations(_, _, _, _), do: []

  defp reactor_step_location(kind, [name, target | _] = args, parent)
       when kind in [:compose, :recurse] do
    %{
      kind: kind,
      name: name,
      target: target,
      parent: parent,
      has_arguments?:
        Enum.any?(
          block_entries(args),
          &match?({kind, _, _} when kind in [:argument, :wait_for], &1)
        )
    }
  end

  defp reactor_step_location(_, _, _), do: nil

  defp block_entries(args) when is_list(args) do
    with options when is_list(options) <- List.last(args),
         {:ok, body} <- Keyword.fetch(options, :do) do
      case body do
        {:__block__, _, entries} -> entries
        entry -> [entry]
      end
    else
      _ -> []
    end
  end

  defp block_entries(_), do: []

  defp parse_source!(source) do
    declarations = source_declarations!(source)
    Enum.each(declarations, &validate_root_style!/1)
    declarations
  end

  defp validate_root_style!(node) do
    if node.block_opener, do: Parser.validate_bare_declaration!(node)
  end

  defp source_declarations!({file, source}),
    do: source_declarations!(file, Parser.parse_with_locations!(file, source))

  defp source_declarations!(file, nodes) do
    case nodes do
      [%Node{name: "spark", arguments: ["1"], children: nil} | declarations] ->
        declarations

      [node | _] ->
        Parser.error!(
          file,
          {node.line, node.column, node.end_column},
          "expected 'spark 1' at the start of the file"
        )

      [] ->
        Parser.error!(file, 1, "expected 'spark 1' at the start of the file")
    end
  end

  defp compile_modules!(declarations, opts) do
    check_declarations? = Keyword.get(opts, :check_declarations?, false)

    behaviors =
      case Behaviors.new(Keyword.get(opts, :behaviors, [])) do
        {:ok, registry} ->
          registry

        {:error, message} ->
          raise CompileError, file: "config/config.exs", line: 1, description: message
      end

    config = %{
      behaviors: behaviors,
      sections: Keyword.get(opts, :sections, %{}),
      extensions: Keyword.get(opts, :extensions, []),
      bindings: Keyword.get(opts, :bindings, %{}),
      check_declarations?: check_declarations?,
      check_resource_references?: Keyword.get(opts, :check_resource_references?, false),
      check_unresolved_fragments?: Keyword.get(opts, :recover_native_checks?, false),
      partially_parsed_modules: Keyword.get(opts, :partially_parsed_modules, MapSet.new()),
      fragment_hosts:
        Map.new(declarations, &{declaration_module!(&1), declared_fragment_host(&1)}),
      catalogs: %{
        types: if(check_declarations?, do: Types.catalog(declarations), else: %{}),
        range_types:
          if(check_declarations?,
            do: range_type_catalog(declarations, Keyword.get(opts, :bindings, %{})),
            else: %{}
          ),
        signals: if(check_declarations?, do: Signals.catalog(declarations), else: %{})
      },
      fragments: %{}
    }

    reject_duplicates!(declarations, &declaration_module!/1, "module")
    {ash_modules, other} = Enum.split_with(declarations, &(&1.name in ["resource", "domain"]))
    {fragment_nodes, other} = Enum.split_with(other, &(&1.name == "fragment"))
    {fragments, config} = emit_fragments(fragment_nodes, config)

    {resource_nodes, domains} = Enum.split_with(ash_modules, &(&1.name == "resource"))
    resources = Enum.map(resource_nodes, &emit_resource(&1, config))

    memberships =
      for %{node: resource, domain: {domain, :generated}, embedded?: false} <- resources do
        {domain, declaration_module!(resource)}
      end
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    domain_sources =
      for %{node: resource, domain_node: node, domain: {domain, :generated}} <- resources do
        {domain, {declaration_module!(resource), node}}
      end
      |> Enum.reverse()
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    declared_domains = Map.new(domains, &{declaration_module!(&1), &1})
    signal_types = Signals.generated_types(declarations)

    {domain_sources, module_diagnostics, module_guards} =
      generated_module_conflicts(
        declarations,
        domain_sources,
        declared_domains,
        signal_types
      )

    if !check_declarations? and module_diagnostics != [] do
      raise hd(module_diagnostics)
    end

    domain_names = Enum.uniq(Map.keys(domain_sources) ++ Map.keys(declared_domains))

    signal_type_owners =
      Map.new(signal_types, fn {type, signals, _signal, _node} ->
        {Module.concat([type]), Module.concat([signals])}
      end)

    {domain_fragments, fragments} = Enum.split_with(fragments, &(&1.scope == :domain))
    {reactor_fragments, early_fragments} = Enum.split_with(fragments, &(&1.scope == :reactor))

    {types, other} =
      Enum.split_with(
        other,
        &(&1.name == "typed_struct" or is_map_key(@type_declarations, &1.name))
      )

    {reactors, supporting} = Enum.split_with(other, &(&1.name == "reactor"))

    {embedded, persisted} = Enum.split_with(resources, & &1.embedded?)

    {type_modules, type_diagnostics} =
      Enum.flat_map_reduce(types, [], &prepare_named_type(&1, &2, config))

    early_modules =
      type_modules ++
        Enum.map(early_fragments, &{&1.node, &1.form}) ++
        Enum.map(supporting, &{&1, emit_other(&1, config)}) ++
        Enum.map(embedded, &{&1.node, &1.form})

    reactor_modules =
      Enum.map(reactor_fragments, &{&1.node, &1.form}) ++
        Enum.map(reactors, &{&1, emit_other(&1, config)})

    # Types and fragments can need compile-time expansion. Persisted resource
    # names normally resolve at runtime, but a struct literal needs its module.
    eager_dependencies =
      MapSet.union(module_names(early_modules), MapSet.new(Map.keys(signal_type_owners)))

    resources_and_types = early_modules ++ Enum.map(persisted, &{&1.node, &1.form})

    ordered_resources_and_types =
      order_modules(
        resources_and_types,
        fn name, body, declarations ->
          MapSet.union(
            compile_dependencies(name, body, eager_dependencies),
            struct_dependencies(body, declarations)
          )
        end,
        :types,
        signal_type_owners
      )

    validate_subtype_hierarchy!(early_modules)

    domains =
      Enum.map(Enum.sort(domain_names), fn name ->
        declaration = declared_domains[name]
        form = emit_domain(name, declaration, Map.get(memberships, name, []), config)

        if declaration do
          {declaration, form}
        else
          [{_, node} | _] = sources = Map.fetch!(domain_sources, name)
          {node, annotate(form, :spark_inferred_domain_sources, sources)}
        end
      end)

    modules =
      ordered_resources_and_types ++
        Enum.map(domain_fragments, &{&1.node, &1.form}) ++ domains

    modules = Enum.map(modules, &add_generated_module_guards(&1, module_guards))
    reactors = order_modules(reactor_modules, &reactor_dependencies/3, :reactors)

    {modules ++ reactors,
     type_diagnostics ++ Enum.map(module_diagnostics, &compile_error_diagnostic/1)}
  end

  defp generated_module_conflicts(declarations, domain_sources, domains, signal_types) do
    declared = Map.new(declarations, &{declaration_module!(&1), &1})

    structs =
      for {type, owner, signal, source} <- signal_types do
        node = source || Map.fetch!(declared, Module.concat([owner]))
        {Module.concat([type]), "signal struct from #{owner} (signal #{inspect(signal)})", node}
      end

    indexes =
      for {module, %{name: "signals"} = node} <- declared do
        {Ash.Signals.Registry.index_module(module), "signal index for #{inspect(module)}", node}
      end

    generated = Enum.group_by(structs ++ indexes, &elem(&1, 0))

    signal_errors =
      for {name, node} <- declared, [{_, description, _} | _] <- [generated[name]] do
        module_conflict(node, "#{inspect(name)} is already generated as a #{description}.")
      end

    duplicate_signal_errors =
      for {name, [_, _ | _] = claims} <- generated, {_, description, node} <- claims do
        module_conflict(
          node,
          "#{inspect(name)} is generated more than once, including as a #{description}."
        )
      end

    collisions =
      for {name, sources} <- domain_sources,
          not Map.has_key?(domains, name),
          description = conflicting_module_description(declared[name], generated[name]),
          into: %{} do
        {name,
         for {_, node} <- sources do
           module_conflict(
             node,
             "Cannot infer domain #{inspect(name)} because it is a #{description}."
           )
         end}
      end

    diagnostics =
      Enum.sort_by(
        signal_errors ++ duplicate_signal_errors ++ List.flatten(Map.values(collisions)),
        &{&1.file, &1.line, &1.column}
      )

    domain_sources = Map.drop(domain_sources, Map.keys(collisions))

    claims =
      Map.new(domain_sources, fn {name, [{_, node} | _]} -> {name, node} end)
      |> Map.merge(Map.new(generated, fn {name, [{_, _, node} | _]} -> {name, node} end))
      |> Map.merge(declared)

    guards =
      for {module, %{name: "resource"}} <- declared,
          target = Module.concat(Inspect, module),
          node = claims[target],
          into: %{} do
        conflict =
          module_conflict(
            node,
            "#{inspect(target)} conflicts with the Inspect implementation generated for #{inspect(module)}."
          )

        {module, [__ash_spark_inspect_conflict__: conflict]}
      end

    hosts =
      for {module, %{name: kind}} <- declared, kind in ["resource", "domain"], do: module

    namespaces = code_interface_conflicts(claims, hosts ++ Map.keys(domain_sources))

    guards =
      Enum.reduce(namespaces, guards, fn {module, conflicts}, guards ->
        attribute = {:__ash_spark_interface_conflicts__, Map.new(conflicts)}
        Map.update(guards, module, [attribute], &[attribute | &1])
      end)

    {domain_sources, diagnostics, guards}
  end

  defp code_interface_conflicts(claims, hosts) do
    hosts = Map.new(hosts, &{inspect(&1), &1})

    claims
    |> Enum.flat_map(fn {target, node} ->
      for prefix <- module_prefixes(target), host = hosts[prefix] do
        conflict =
          module_conflict(
            node,
            "#{inspect(target)} conflicts with a code interface namespace generated by #{inspect(host)}."
          )

        {host, {target, conflict}}
      end
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp module_prefixes(module) do
    module
    |> Module.split()
    |> Enum.drop(-1)
    |> Enum.scan(&(&2 <> "." <> &1))
  end

  # Native Ash checks the claims when it actually generates an implementation or interface.
  defp add_generated_module_guards(
         {node,
          {:defmodule, meta, [module, [do: {:__block__, block_meta, [use | statements]}]]} = form},
         attributes
       ) do
    case Map.fetch(attributes, module) do
      {:ok, claims} ->
        guards =
          for {key, value} <- claims do
            statement =
              quote do
                Module.put_attribute(__MODULE__, unquote(key), unquote(Macro.escape(value)))
              end

            annotate(statement, :spark_module_guard, true)
          end

        form =
          {:defmodule, meta,
           [module, [do: {:__block__, block_meta, [use | guards ++ statements]}]]}

        {node, form}

      :error ->
        {node, form}
    end
  end

  defp conflicting_module_description(%{name: kind}, _generated), do: "declared #{kind} module"
  defp conflicting_module_description(nil, [{_, description, _} | _]), do: description
  defp conflicting_module_description(nil, _generated), do: nil

  defp module_conflict(node, message) do
    {line, column, end_column} =
      case node.argument_tokens do
        [{token, {line, column}} | _] -> {line, column, column + Parser.utf16_length(token)}
        [] -> {node.line, node.column, node.end_column}
      end

    Parser.Error.exception(
      file: node.file,
      line: line,
      column: column,
      end_column: end_column,
      description: message
    )
  end

  defp generated_signal_type_owners(declarations) do
    Map.new(Signals.generated_type_owners(declarations), fn {type, signals} ->
      {Module.concat([type]), Module.concat([signals])}
    end)
  end

  defp render_form(form) do
    # Render non-final do entries as explicit tuples. Macro.to_string/1
    # otherwise treats any do keyword as the start of a block and can
    # move the following keywords into its body.
    form
    |> Macro.postwalk(fn
      [_ | _] = entries ->
        if Keyword.keyword?(entries) and Keyword.has_key?(Enum.drop(entries, -1), :do) do
          Enum.map(entries, fn {key, value} -> {:{}, [], [key, value]} end)
        else
          entries
        end

      other ->
        other
    end)
    |> Macro.to_string()
  end

  @doc false
  def generated?(source), do: String.starts_with?(source, @header)

  @doc false
  def error!(%Node{file: file, line: line}, message),
    do: raise(CompileError, file: file, line: line, description: message)

  @doc false
  def name!(node, value) do
    if Ash.SparkFile.Identifier.name?(value) do
      String.to_atom(value)
    else
      error!(node, "expected a name, got #{inspect(value)}")
    end
  end

  @doc false
  def module!(node, value) do
    if is_binary(value) and
         Regex.match?(~r/\A[A-Z][A-Za-z_0-9]*(?:\.[A-Z][A-Za-z_0-9]*)*\z/, value) do
      Module.concat([value])
    else
      error!(node, "expected an Elixir module name, got #{inspect(value)}")
    end
  end

  @doc false
  def call(name, args), do: {name, [], args}

  @doc false
  def block(name, args, body), do: call(name, args ++ [[do: {:__block__, [], body}]])

  defp declaration_module!(%Node{name: kind, arguments: [name], children: children} = node)
       when (kind in ["resource", "domain"] or is_map_key(@other_declarations, kind)) and
              is_list(children),
       do: module!(node, name)

  defp declaration_module!(
         %Node{name: kind, arguments: [name | options], children: children} = node
       )
       when is_map_key(@type_declarations, kind) and (is_list(children) or options != []),
       do: module!(node, name)

  defp declaration_module!(
         %Node{name: "fragment", arguments: [name, "for", scope], children: children} = node
       )
       when is_map_key(@fragment_hosts, scope) and is_list(children),
       do: module!(node, name)

  defp declaration_module!(%Node{name: "fragment"} = node),
    do:
      error!(
        node,
        "expected 'fragment ModuleName for resource|domain|signals|typed_struct|reactor do ... end'"
      )

  defp declaration_module!(node),
    do:
      error!(
        node,
        "expected a resource, domain, enum, new_type, typed_struct, signals, reactor, or fragment block"
      )

  defp domain_for!(resource, directive, options, embedded?) do
    case directive do
      nil ->
        case Keyword.fetch(options, :domain) do
          {:ok, domain} -> {domain, :external}
          :error when embedded? -> {nil, :external}
          :error -> error!(resource, "resource must declare its domain with 'domain ModuleName'")
        end

      node ->
        Parser.validate_bare_declaration!(node)
        {domain, _origin} = declaration = domain_declaration!(node)

        if Keyword.get(options, :domain, domain) != domain do
          error!(node, "conflicting domain declaration and use_options domain")
        end

        declaration
    end
  end

  defp domain_declaration!(%Node{arguments: [domain], children: nil})
       when domain in ["none", "nil"],
       do: {nil, :external}

  defp domain_declaration!(%Node{arguments: [domain], children: nil} = node),
    do: {module!(node, domain), :generated}

  defp domain_declaration!(%Node{arguments: [domain, "external"], children: nil} = node),
    do: {module!(node, domain), :external}

  defp domain_declaration!(node),
    do:
      error!(
        node,
        "expected 'domain ModuleName', 'domain ModuleName external', 'domain nil', or 'domain none'"
      )

  defp declared_fragment_host(%Node{name: "fragment", arguments: [_, "for", kind]}) do
    {scope, _host} = Map.fetch!(@fragment_hosts, kind)
    {:fragment, scope}
  end

  defp declared_fragment_host(_node), do: :not_fragment

  defp emit_fragments(nodes, config) do
    prepared =
      Enum.map(nodes, fn %Node{arguments: [_, _, kind]} = node ->
        {scope, host} = Map.fetch!(@fragment_hosts, kind)
        sections = prepare_sections(scope, node.children, config, of: host)
        %{node: node, module: declaration_module!(node), sections: sections}
      end)

    by_module = Map.new(prepared, &{&1.module, &1})

    config =
      Enum.reduce(prepared, config, fn fragment, config ->
        emit_fragment(fragment, by_module, config, [])
      end)

    {Enum.map(prepared, &Map.fetch!(config.fragments, &1.module)), config}
  end

  defp emit_fragment(fragment, by_module, config, path) do
    %{module: module, node: node, sections: {scope, options, _, _, fragment_sources, _}} =
      fragment

    if module in path do
      cycle = Enum.reverse([module | path]) |> Enum.map_join(" -> ", &inspect/1)
      error!(node, "circular fragment attachment: #{cycle}")
    end

    if Map.has_key?(config.fragments, module) do
      config
    else
      attachments = List.wrap(options[:fragments])

      config =
        Enum.reduce(attachments, config, fn child, config ->
          case Map.get(by_module, child) do
            %{sections: {^scope, _, _, _, _, _}} = attached ->
              emit_fragment(attached, by_module, config, [module | path])

            _ ->
              config
          end
        end)

      {options, statements, extensions, _} =
        emit_prepared_sections(fragment.sections, config, node)

      {expanded_attachments, options} = Keyword.pop(options, :fragments, [])
      attachments = Enum.filter(attachments, &(&1 in expanded_attachments))

      if module in expanded_attachments do
        error!(
          node,
          "circular fragment attachment through a compiled fragment: #{inspect(module)}"
        )
      end

      inherited = Declarations.inherited_extensions(scope, expanded_attachments, config.fragments)
      extensions = if scope == :reactor, do: [Ash.Reactor | extensions], else: extensions
      options = with_extensions(options, extensions ++ inherited)
      body = [use(Spark.Dsl.Fragment, options, []) | statements] ++ fragment_metadata(attachments)
      form = block(:defmodule, [module], body)

      fragment = %{
        node: node,
        scope: scope,
        form: form,
        options: options,
        extensions: Declarations.fragment_extensions(scope, options),
        attachments: attachments,
        fragment_sources: fragment_sources
      }

      %{config | fragments: Map.put(config.fragments, module, fragment)}
    end
  end

  defp fragment_metadata([]), do: []

  defp fragment_metadata(attachments) do
    [
      quote do
        @doc false
        def __ash_spark_fragment_attachments__, do: unquote(attachments)
      end
    ]
  end

  defp prepare_named_type(node, diagnostics, config) do
    {[{node, emit_named_type(node, config)}], diagnostics}
  rescue
    error in [Parser.Error, CompileError] ->
      if config.check_declarations? do
        {[], [compile_error_diagnostic(error, node) | diagnostics]}
      else
        reraise error, __STACKTRACE__
      end
  end

  defp emit_named_type(%Node{name: "typed_struct"} = node, config),
    do: emit_other(node, config)

  defp emit_named_type(node, config), do: emit_type(node, config)

  defp order_modules(modules, dependencies_for, kind, generated_type_owners \\ %{}) do
    names = module_names(modules)
    references = MapSet.union(names, MapSet.new(Map.keys(generated_type_owners)))

    dependencies =
      Enum.map(modules, fn {node, {:defmodule, _, [name, [do: body]]} = form} ->
        dependencies =
          name
          |> dependencies_for.(body, references)
          |> MapSet.new(&Map.get(generated_type_owners, &1, &1))

        {node, form, name, dependencies}
      end)

    emit_in_dependency_order(dependencies, MapSet.new(), kind)
  end

  defp module_names(modules),
    do: MapSet.new(modules, fn {_node, {:defmodule, _, [name, _]}} -> name end)

  defp struct_dependencies(body, declarations) do
    {_body, dependencies} =
      Macro.prewalk(body, MapSet.new(), fn
        {:%, _, [module, _]} = node, dependencies ->
          if MapSet.member?(declarations, module),
            do: {node, MapSet.put(dependencies, module)},
            else: {node, dependencies}

        node, dependencies ->
          {node, dependencies}
      end)

    dependencies
  end

  # Lazy initialization can defer recursive constraints. A chain of subtypes
  # still needs to reach an underlying type.
  defp validate_subtype_hierarchy!(modules) do
    new_types = Enum.filter(modules, fn {node, _form} -> node.name == "new_type" end)

    order_modules(new_types, &subtype_dependencies/3, :subtypes)
  end

  defp subtype_dependencies(
         _name,
         {:__block__, _, [{:use, _, [Ash.Type.NewType, options]}]},
         names
       ),
       do: referenced_modules(options[:subtype_of], names)

  # Enum values are data, including atoms whose names happen to match modules.
  defp compile_dependencies(_name, {:__block__, _, [{:use, _, [Ash.Type.Enum, _]}]}, _names),
    do: MapSet.new()

  defp compile_dependencies(
         _name,
         {:__block__, _, [{:use, _, [Ash.Type.NewType, options]}]},
         names
       ) do
    if options[:lazy_init?] == true,
      do: MapSet.new(),
      else: referenced_modules(options, names)
  end

  defp compile_dependencies(_name, body, names), do: referenced_modules(body, names)

  defp reactor_dependencies(_name, body, names) do
    {_body, dependencies} =
      Macro.prewalk(body, MapSet.new(), fn
        {:use, _, [Ash.Reactor, options]} = node, dependencies when is_list(options) ->
          attachments = MapSet.new(List.wrap(options[:fragments]))
          {node, MapSet.union(dependencies, MapSet.intersection(attachments, names))}

        {step, _, [_, target | _]} = node, dependencies when step in [:compose, :recurse] ->
          if MapSet.member?(names, target),
            do: {node, MapSet.put(dependencies, target)},
            else: {node, dependencies}

        node, dependencies ->
          {node, dependencies}
      end)

    dependencies
  end

  defp referenced_modules(body, names) do
    {_body, dependencies} =
      Macro.prewalk(body, MapSet.new(), fn
        {:relationships, meta, [[do: {:__block__, block_meta, entities}]]}, dependencies ->
          # Spark resolves relationship destinations without a compile-time dependency.
          entities =
            Enum.map(entities, fn
              {kind, entity_meta, [name, _destination | rest]}
              when kind in [:belongs_to, :has_one, :has_many, :many_to_many] ->
                {kind, entity_meta, [name, nil | rest]}

              entity ->
                entity
            end)

          {{:relationships, meta, [[do: {:__block__, block_meta, entities}]]}, dependencies}

        {option, value}, dependencies when option in [:default, :update_default] ->
          {default_references(value), dependencies}

        {option, _, [value]}, dependencies when option in [:default, :update_default] ->
          {default_references(value), dependencies}

        node, dependencies ->
          if MapSet.member?(names, node),
            do: {node, MapSet.put(dependencies, node)},
            else: {node, dependencies}
      end)

    dependencies
  end

  # Module names can be stored as data in defaults. Struct construction and
  # other calls can still need a compiled module while expanding the DSL.
  defp default_references({:&, _, _}), do: []
  defp default_references({:%, _, [module, fields]}), do: [module | default_references(fields)]

  defp default_references({kind, _, entries}) when kind in [:{}, :%{}],
    do: default_references(entries)

  defp default_references({left, right}), do: default_references([left, right])

  defp default_references(values) when is_list(values),
    do: Enum.flat_map(values, &default_references/1)

  defp default_references(call) when is_tuple(call), do: [call]
  defp default_references(_value), do: []

  defp emit_in_dependency_order([], _compiled, _kind), do: []

  defp emit_in_dependency_order(modules, compiled, kind) do
    {available, pending} =
      Enum.split_with(modules, fn {_node, _form, _name, dependencies} ->
        MapSet.subset?(dependencies, compiled)
      end)

    if available == [] do
      [{node, _, _, _} | _] = pending
      cycle = Enum.map_join(pending, ", ", fn {_, _, name, _} -> inspect(name) end)

      error!(node, dependency_error(kind, cycle))
    end

    compiled =
      Enum.reduce(available, compiled, fn {_, _, name, _}, acc -> MapSet.put(acc, name) end)

    Enum.map(available, fn {node, form, _, _} -> {node, form} end) ++
      emit_in_dependency_order(pending, compiled, kind)
  end

  defp dependency_error(:types, cycle),
    do:
      "cannot order dependent types: #{cycle}; check type references or use lazy initialization for recursive new types"

  defp dependency_error(:subtypes, pending),
    do: "cyclic new-type subtypes: #{pending}. Subtype chains must reach an underlying type"

  defp dependency_error(:reactors, cycle),
    do: "cannot order dependent Reactors: #{cycle}; check compose and recurse references"

  defp range_type_catalog(declarations, bindings) do
    for %{name: "new_type"} = node <- declarations,
        options when is_list(options) <- [range_type_options(node, bindings)],
        into: %{} do
      {Atom.to_string(declaration_module!(node)), options}
    end
  end

  defp range_type_options(node, bindings) do
    {_, required, schema} = Map.fetch!(@type_declarations, node.name)
    Declarations.type_options!(node, required, Keyword.keys(schema), bindings)
  rescue
    _ in [Parser.Error, CompileError] -> nil
  end

  defp emit_type(node, config) do
    {module, required, schema} = Map.fetch!(@type_declarations, node.name)
    options = Declarations.type_options!(node, required, Keyword.keys(schema), config.bindings)

    declaration = block(:defmodule, [declaration_module!(node)], [use(module, options, [])])

    if config.check_declarations? && node.name == "new_type" do
      {name, meta, arguments} = declaration

      catalog = config.catalogs.types

      diagnostics =
        case Types.diagnostics(node, [:new_type], catalog) do
          [] ->
            Types.new_type_constraint_diagnostics(
              node,
              options[:constraints],
              catalog,
              config.catalogs.range_types
            )

          diagnostics ->
            diagnostics
        end

      {name, Keyword.put(meta, :spark_diagnostics, diagnostics), arguments}
    else
      declaration
    end
  end

  defp emit_other(declaration, config) do
    {scope, module} = Map.fetch!(@other_declarations, declaration.name)
    {options, statements, extensions} = emit_sections(scope, declaration, config)

    # Ash.TypedStruct defines its struct when the section closes, including when
    # every field comes from a fragment.
    statements =
      if scope == :typed_struct and options[:fragments] not in [nil, []] and
           not Enum.any?(statements, &match?({:typed_struct, _, _}, &1)) do
        [block(:typed_struct, [], []) | statements]
      else
        statements
      end

    block(:defmodule, [declaration_module!(declaration)], [
      use(module, options, extensions) | statements
    ])
  end

  defp emit_domain(name, declaration, resources, config) do
    {options, body, extensions} = emit_sections(:domain, declaration, config)
    body = register_resources(body, resources, List.wrap(options[:fragments]))
    block(:defmodule, [name], [use(Ash.Domain, options, extensions) | body])
  end

  defp emit_resource(resource, config) do
    nodes = unwrap_sections!(:resource, resource.children, config)
    {directives, nodes} = Enum.split_with(nodes, &(&1.name in ["domain", "storage"]))
    {directives, duplicate_errors} = resource_directives(directives, config.check_declarations?)
    {storage, storage_errors} = storage_options(directives, config.check_declarations?)

    module = declaration_module!(resource)

    {options, body, extensions, fragment_attachments} =
      :resource
      |> prepare_unwrapped_sections(nodes, config, storage)
      |> emit_prepared_sections(Map.put(config, :resource_module, module), resource)

    embedded? = Declarations.embedded_resource?(options, config.fragments)
    domain_node = Enum.find(directives, &(&1.name == "domain"))

    {{domain, _origin} = domain_info, body} =
      resource_domain(
        resource,
        domain_node,
        options,
        embedded? or (storage_errors != [] and not Keyword.has_key?(options, :data_layer)),
        body,
        config.check_declarations?
      )

    body = prepend_diagnostics(body, duplicate_errors ++ storage_errors)
    resource_use = use(Ash.Resource, Keyword.put(options, :domain, domain), extensions)

    form =
      :defmodule
      |> block([module], [resource_use | body])
      |> annotate(:spark_fragment_attachments, fragment_attachments)
      |> annotate(:spark_domain_range, resource_domain_range(domain_node, nodes))

    %{
      node: resource,
      domain_node: domain_node,
      form: form,
      domain: domain_info,
      embedded?: embedded?
    }
  end

  defp resource_domain_range(%Node{argument_tokens: [{text, {line, column}} | _]}, _nodes),
    do: {line, column, column + Parser.utf16_length(text)}

  defp resource_domain_range(nil, nodes) do
    Enum.find_value(Enum.reverse(nodes), fn
      %Node{name: "use_options"} = node -> Declarations.use_option_range(node, "domain")
      _ -> nil
    end)
  end

  defp resource_domain_range(_directive, _nodes), do: nil

  defp resource_domain(resource, directive, options, embedded?, body, check?) do
    {domain_for!(resource, directive, options, embedded?), body}
  rescue
    error in [Parser.Error, CompileError] ->
      if check? do
        diagnostic = compile_error_diagnostic(error, directive || resource)
        {{nil, :external}, prepend_diagnostics(body, [diagnostic])}
      else
        reraise error, __STACKTRACE__
      end
  end

  defp resource_directives(directives, false) do
    reject_duplicates!(directives, & &1.name, "resource section")
    {directives, []}
  end

  defp resource_directives(directives, true),
    do: unique_declarations(directives, & &1.name, "resource section")

  defp unique_declarations(nodes, key, description) do
    {nodes, {_seen, diagnostics}} =
      Enum.flat_map_reduce(nodes, {MapSet.new(), []}, fn node, {seen, diagnostics} ->
        value = key.(node)

        if MapSet.member?(seen, value) do
          diagnostic = %{
            file: node.file,
            line: node.line,
            column: node.column,
            end_column: node.end_column,
            severity: :error,
            message: "duplicate #{description} #{inspect(value)}"
          }

          {[], {seen, [diagnostic | diagnostics]}}
        else
          {[node], {MapSet.put(seen, value), diagnostics}}
        end
      end)

    {nodes, diagnostics}
  end

  defp storage_options(directives, check?) do
    node = Enum.find(directives, &(&1.name == "storage"))
    {storage_options!(node), []}
  rescue
    error in Parser.Error ->
      if check? do
        {[], [compile_error_diagnostic(error)]}
      else
        reraise error, __STACKTRACE__
      end
  end

  defp storage_options!(nil), do: []

  defp storage_options!(%Node{arguments: [storage], children: nil} = node) do
    Parser.validate_bare_declaration!(node)

    case storage_data_layer(storage) do
      {:ok, data_layer} ->
        [data_layer: data_layer]

      :error ->
        storage = if match?({:symbol, _}, storage), do: elem(storage, 1), else: storage
        position = List.first(node.argument_tokens, {node.line, node.column, node.end_column})
        Parser.error!(node.file, position, "unknown storage #{inspect(storage)}")
    end
  end

  defp storage_options!(node) do
    Parser.error!(
      node.file,
      {node.line, node.column, node.end_column},
      "invalid storage declaration"
    )
  end

  defp prepend_diagnostics(body, []), do: body

  defp prepend_diagnostics(body, diagnostics),
    do: [{:__block__, [spark_diagnostics: diagnostics], []} | body]

  defp register_resources(body, [], _fragments), do: body

  defp register_resources(body, resources, fragments) do
    case Enum.split_while(body, &(elem(&1, 0) != :resources)) do
      {_, []} ->
        [block(:resources, [], inferred_registrations(resources, fragments)) | body]

      {before, [{:resources, meta, [options]} | later]} ->
        {block_meta, declarations} =
          case Keyword.get(options, :do) do
            {:__block__, block_meta, declarations} -> {block_meta, declarations}
            nil -> {[], []}
          end

        explicit =
          for {:resources, _, args} <- body,
              {:resource, _, [resource | _]} <- block_entries(args),
              do: resource

        implicit = inferred_registrations(resources -- explicit, fragments)
        options = Keyword.put(options, :do, {:__block__, block_meta, declarations ++ implicit})
        before ++ [{:resources, meta, [options]} | later]
    end
  end

  defp inferred_registrations(resources, []) do
    Enum.map(resources, &annotate(call(:resource, [&1]), :spark_inferred_resource, &1))
  end

  defp inferred_registrations(resources, fragments) do
    # The fragment may be declared in this generation batch, so inspect it when the
    # generated domain compiles. A bare registration would take precedence over
    # the fragment's namespace when Ash merges resource references.
    Enum.map(resources, fn resource ->
      entry =
        quote do
          if !Enum.any?(unquote(fragments), fn fragment ->
               unquote(resource) in Ash.Domain.Info.resources(fragment.spark_dsl_config())
             end) do
            resource(unquote(resource))
          end
        end

      annotate(entry, :spark_inferred_resource, resource)
    end)
  end

  defp annotate({name, meta, args}, key, value), do: {name, Keyword.put(meta, key, value), args}

  defp emit_sections(scope, declaration, config) do
    nodes = if declaration, do: declaration.children, else: []

    {options, body, extensions, _} =
      scope
      |> prepare_sections(nodes, config, [])
      |> emit_prepared_sections(config, declaration)

    {options, body, extensions}
  end

  defp prepare_sections(scope, nodes, config, options) do
    prepare_unwrapped_sections(scope, unwrap_sections!(scope, nodes, config), config, options)
  end

  defp unwrap_sections!(scope, nodes, config) do
    if Map.has_key?(config.sections, {scope, "dsl"}), do: nodes, else: unwrap_dsl!(nodes)
  end

  defp prepare_unwrapped_sections(scope, nodes, config, options) do
    sections = config.sections
    {custom, declarations} = Enum.split_with(nodes, &is_map_key(sections, {scope, &1.name}))
    reject_duplicates!(custom, & &1.name, "#{scope} section")

    {declarations, options, fragment_sources, diagnostics} =
      Declarations.prepare(
        scope,
        declarations,
        config.bindings,
        options,
        config.check_declarations?
      )

    {scope, options, declarations, custom, fragment_sources, diagnostics}
  end

  defp unwrap_dsl!(nodes) do
    reject_duplicates!(Enum.filter(nodes, &(&1.name == "dsl")), & &1.name, "DSL block")

    Enum.flat_map(nodes, fn
      %Node{name: "dsl", arguments: [], children: children} when is_list(children) ->
        children

      %Node{name: "dsl"} = node ->
        error!(node, "expected a dsl block")

      node ->
        [node]
    end)
  end

  defp emit_prepared_sections(
         {scope, options, declarations, custom, fragment_sources, diagnostics},
         config,
         declaration
       ) do
    sections = config.sections
    attachments = List.wrap(options[:fragments])

    {extensions, custom_body} =
      Enum.map(custom, fn node ->
        {module, function} = Map.fetch!(sections, {scope, node.name})

        apply(module, function, [node])
      end)
      |> Enum.unzip()

    extensions = Enum.uniq(Enum.reject(extensions, &is_nil/1))
    {schema_nodes, quoted_body} = Enum.split_with(custom_body, &match?(%Node{}, &1))

    {options, body} =
      Declarations.emit(
        scope,
        declarations ++ schema_nodes,
        config,
        options,
        extensions,
        fragment_sources,
        declaration
      )

    fragment_attachments =
      if scope == :resource and config.check_declarations? do
        Declarations.fragment_attachment_locations(
          List.wrap(options[:fragments]),
          attachments,
          fragment_sources,
          config.fragments
        )
      else
        []
      end

    {options, prepend_diagnostics(body ++ quoted_body, diagnostics), extensions,
     fragment_attachments}
  end

  defp use(module, options, []) do
    call(:use, if(options == [], do: [module], else: [module, options]))
  end

  defp use(module, options, extensions), do: use(module, with_extensions(options, extensions), [])

  defp with_extensions(options, []), do: options

  defp with_extensions(options, extensions),
    do: Keyword.update(options, :extensions, extensions, &Enum.uniq(&1 ++ extensions))

  defp reject_duplicates!(nodes, key, description) do
    Enum.reduce(nodes, MapSet.new(), fn node, seen ->
      value = key.(node)

      if MapSet.member?(seen, value),
        do: error!(node, "duplicate #{description} #{inspect(value)}")

      MapSet.put(seen, value)
    end)
  end
end
