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
  Domain modules are generated from resource membership, with optional explicit
  domain blocks for domain configuration. To refer to a domain managed by the
  host application, use `domain MyApp.Blog external` or
  `use_options do domain MyApp.Blog end`. When using these forms, the host domain
  registers the resource. Use `domain nil`, `domain none`, or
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
  the resource and register that resource in the existing domain.

  In a Spark file, the active DSL schema gives declaration names their meaning.
  Ash supplies resource, domain, action, and attribute schemas to this compiler.
  Other DSL hosts can give the same syntax a different meaning.

  When the application depends on `ash_graphql`, AshGraphql supplies the
  `graphql` section through the same extension selection as registered extensions.
  Sections accept native
  AshGraphql declarations and options, including `graphql type: Post` on a
  resource. Domain queries and mutations can also
  name their target as `Resource.action`, for example
  `get post, MyApp.Blog.Post.read`.

  Write core Ash sections directly in a resource or domain. Follow the usual
  Ash DSL layout: call declarations without parentheses, keep parentheses on
  helpers used as values, and use `do` and `end` for blocks. Zero-argument
  helpers such as `timestamps()` keep their parentheses.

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
  Use `Elixir.Ash.Expr.expr` or `Elixir.Ash.Query.filter` to start from the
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
  options. An explicit keyword list works too, as in
  `use_options([domain: nil, primary_read_warning?: false])`. Embedded resources can omit the domain with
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
          subtype_of string
          constraints [min_length: 3]
      end

  Named types can also put options on the declaration, for example
  `new_type MyApp.Title subtype_of: string, constraints: [min_length: 3]`.
  Named types also accept an explicit keyword list, as in
  `new_type(MyApp.Title, [subtype_of: :string])`. An inline declaration
  can still have a block for additional options.

  Use `{:array, :element_type}` or `(array, element_type)` for an array.
  Tuples can use braces, as in `default {:draft}`, `default: {"draft", 1}`,
  and `change {MyApp.Change, []}`. Use `default({})` for an empty tuple.
  Resource, domain, fragment, and DSL section blocks use `do` and `end`.
  Tuple values can also use parentheses. In an expression, `(value)` groups
  the value, while `(value,)` and `{value}` are single-element tuples.
  An array of named tuple fields can declare constraints and a literal default.

      attribute checkpoints, {:array, :tuple},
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

  A named section can use inline keyword options, such as
  `ets private?: true`, or put its options inside a `do … end` block.

  A relationship load for a module-backed calculation can use a named
  Ash read query, such as
  `load: [comments: Ash.Query.for_read(MyApp.Comment, :visible, %{listed: true})]`.
  Use `Ash.Query.build(MyApp.Comment, filter: expr(published?), sort: [title: :asc])`
  for a query without a named action. Native `Ash.Query.build` options apply
  in order. Pass a resource, an `Ash.Query.new` call, or a named read query
  to `Ash.Query.build`. A named read is prepared during compilation. The
  referenced resource and any domain needed to prepare the read are
  compiled before the caller when declared in the same batch. Calculation
  and domain fragments participate in that ordering. Query stages compose
  with `|>`. A filter expression can follow `Ash.Query.filter do` in a
  pipeline or `Ash.Query.filter(MyApp.Comment) do` in a direct call.
  Close the expression with `end`. Use `filter`, `filter_input`, `sort`, `sort_input`, `default_sort`,
  `distinct`, `distinct_sort`, `limit`, `offset`, `load`, `select`, `deselect`,
  and `ensure_selected` to shape the query. Use `Ash.Query.unset([:limit, :offset])`
  in a pipeline to reset query clauses. Use `calculate` with an `expr(...)`
  or a calculation module. Load an existing calculation under a different name
  with `Ash.Query.load_calculation_as(:headline, :display_title, args: %{suffix: "!"})`
  in a pipeline. Use `Ash.Query.aggregate(:comment_count, :count, :comments)`
  to add an aggregate to the query. An aggregate can take a relationship path,
  an unrelated resource, and native aggregate options such as `query: [filter: expr(visible?)]`.
  Aggregate a computed value with `expr: expr(amount * quantity), expr_type: :decimal`.
  Use `join_filters: %{[:comments] => expr(visible?)}` to filter a specific join.
  Use `set_context` and `set_tenant` for context and tenancy,
  and `as_of` with a UTC datetime for historical reads. Use `set_argument`,
  `set_arguments`, and `delete_argument` before `for_read` to prepare inputs.
  Use `page(limit: 10, count: true)` for pagination, `timeout` for a timeout
  supported by the data layer, `unload` to remove loads, and `put_context`
  to update one context key. Use `set_domain` to set the query domain,
  `load_through(:attribute, :annotation, [:display_label])` to load through a
  typed field, and `lock` to request a lock supported by the data layer.

      load: [
        comments: MyApp.Comment
          |> Ash.Query.for_read(:visible, %{listed: true})
          |> Ash.Query.filter(published?)
          |> Ash.Query.sort(title: :asc)
          |> Ash.Query.limit(10)
      ]

  Use `Ash.Query.combination_of` with `Ash.Query.Combination.base`, `union`,
  `union_all`, `except`, or `intersect` to combine query branches. Each
  branch takes Ash's combination options, including a local filter, sort,
  selection, and calculated fields. The outer query can refer to those
  fields with `^combinations(:field)`.

      MyApp.Comment
      |> Ash.Query.combination_of([
        Ash.Query.Combination.base(filter: expr(published?)),
        Ash.Query.Combination.union(filter: expr(featured?))
      ])

  Typed literals are available in options and expressions. For example:

      attribute amount, decimal, default: decimal("10.10")
      calculate adjusted_amount, decimal, expr(amount + ^Decimal.new("0.0816"))
      attribute expires, date, default: date("2026-12-04")
      attribute delay, duration, default: Duration.new!(day: 1, microsecond: {1000, 6})
      calculate tomorrow, date, expr(expires + duration(day: 1))

  Use `Decimal.from_float(0.25)` to convert a floating-point literal.
  When supported by the installed Decimal version, `Decimal.new("10.10", max_digits: 4)`
  applies explicit limits to a decimal string.

  Native temporal constructors also accept static arguments, for example
  `Date.new!(2026, 12, 4)`, `Time.from_iso8601!("08:30:00")`, and
  `DateTime.from_unix!(5_000, :millisecond)`. These use `Calendar.ISO` and
  the configured time-zone database when a time zone is needed.

  Use static timer conversions such as `timeout :timer.seconds(30)` for
  settings that take milliseconds. `:timer.minutes`, `:timer.hours`, and
  `:timer.hms` also accept numeric literals.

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
  text. `Regex.compile!("^draft$", [:caseless])` also accepts a static pattern
  with either a flags string or a list of regex options.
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

  Share declarations through a Spark fragment. Attach the fragment under
  `use_options do fragments [MyApp.SharedFields] end` in a resource. Attached
  fragments also make their extensions available to the host's sections.
  You can attach fragments across multiple `fragments` options. A fragment can
  also attach fragments of the same kind. The generator includes each
  attachment once in declaration order and expands nested attachments as it
  encounters them. Fragments from a separate
  generation batch and Elixir-authored fragments must be compiled before
  generating their consumers.

      fragment MyApp.SharedFields for resource do
          attributes do
              attribute status, atom, default: :draft
          end
      end

  Aggregates and their `join_filter` declarations accept dotted paths such as
  `comment.bite.group.memberships`. Use the same syntax in a `through` option
  on a `has_one` or `has_many` relationship, for example
  `through post_tags.tag`. The equivalent list forms are also available.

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

      calculate band, string, expr(cond do
          points >= 10 -> "high"
          true -> "low"
      end)

  Use `if(condition) do value else other_value end` or
  `if condition, do: value, else: other_value` for a two-way branch. Omit
  `else` to return `nil` when the condition is false.

  Use `^42`, `^[:draft, :published]`, or `^%{enabled: true}` to pin a static
  value. Named host implementations can use `^implementation(name)`. Inline
  aggregates can take an explicit query, such as
  `count(comments, query: ^Ash.Query.filter(MyApp.Comment, approved?))`.
  Parenthesize a pinned pipeline, as in
  `count(comments, query: ^(MyApp.Comment |> Ash.Query.filter(approved?)))`.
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
  A named host function can be referenced directly as `&Module.function/arity`.
  For example, use `default &Ash.UUID.generate/0` or
  `expr(fragment(&MyApp.Format.label/1, title))`. The module may be
  `__MODULE__`, a relative module such as `__MODULE__.Hooks`, or an
  Erlang module such as `:erlang`.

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
  Query pipelines also accept named callbacks, for example
  `Ash.Query.before_action(implementation(read_before))` and
  `Ash.Query.after_action(&MyApp.Posts.after_read/2)`.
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

  alias Ash.SparkFile.{Declarations, Expression, Parser, Signals, Types}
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
    "signals" => {:signals, Ash.Signals}
  }

  @doc false
  def storage_names, do: Map.keys(@storage)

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
    |> compile_modules!(opts)
    |> render_source()
  rescue
    error in Parser.Error -> reraise Parser.Error.to_compile_error(error), __STACKTRACE__
  end

  @doc false
  def compile_with_diagnostics(sources, opts) do
    case parse_sources(sources) do
      {declarations, []} -> {:ok, declarations |> compile_modules!(opts) |> render_source()}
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
      declarations
      |> compile_modules!(Keyword.put(opts, :check_declarations?, true))
      |> render_diagnostics(header_diagnostics)
    rescue
      error in [Parser.Error, CompileError] ->
        {:invalid, sort_diagnostics([compile_error_diagnostic(error) | header_diagnostics])}
    end
  end

  defp parse_sources(sources, recover_declarations? \\ false) do
    Enum.flat_map_reduce(sources, [], fn source, diagnostics ->
      try do
        if recover_declarations? do
          {declarations, errors} =
            source
            |> source_declarations!()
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

  defp render_diagnostics(modules, parser_diagnostics) do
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

    diagnostics = parser_diagnostics ++ schema_diagnostics

    if diagnostics == [] do
      render_with_locations(modules)
    else
      {:invalid, sort_diagnostics(diagnostics)}
    end
  end

  defp sort_diagnostics(diagnostics),
    do: Enum.sort_by(diagnostics, &{&1.file, &1.line, Map.get(&1, :column, 0)})

  defp render_with_locations(modules) do
    {forms, {_next_line, locations}} =
      Enum.map_reduce(modules, {2, []}, fn {node, form}, {first, locations} ->
        source = render_form(form)
        size = length(:binary.matches(source, "\n")) + 1
        parsed = Code.string_to_quoted!(source, line: first, token_metadata: true)
        {:defmodule, _, [module, _]} = form

        location = %{
          first: first,
          last: first + size - 1,
          file: node.file,
          line: node.line,
          column: node.column,
          end_column: node.end_column
        }

        entries = entry_locations(form, parsed, node.file)

        {source,
         {first + size + 1,
          [%{location: location, module: inspect(module), entries: entries} | locations]}}
      end)

    {@header <> Enum.join(forms, "\n\n") <> "\n", Enum.reverse(locations)}
  end

  defp entry_locations(
         {name, original_meta, original_args},
         {name, generated_meta, generated_args},
         file
       ) do
    children =
      original_args
      |> block_entries()
      |> Enum.zip(block_entries(generated_args))
      |> Enum.flat_map(fn {original, generated} -> entry_locations(original, generated, file) end)

    case original_meta[:spark_range] do
      nil ->
        children

      {line, column, end_column} ->
        first = generated_meta[:line]
        last = generated_meta[:end][:line] || generated_meta[:closing][:line] || first

        location = %{
          first: first,
          last: last,
          file: file,
          line: line,
          column: column,
          end_column: end_column
        }

        children ++ [location]
    end
  end

  defp entry_locations(_, _, _), do: []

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

  defp source_declarations!({file, source}) do
    case Parser.parse_with_locations!(file, source) do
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

    config = %{
      sections: Keyword.get(opts, :sections, %{}),
      extensions: Keyword.get(opts, :extensions, []),
      bindings: Keyword.get(opts, :bindings, %{}),
      check_declarations?: check_declarations?,
      catalogs: %{
        types: if(check_declarations?, do: Types.catalog(declarations), else: %{}),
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
      for %{node: resource, domain: {domain, :generated}} <- resources do
        {domain, declaration_module!(resource)}
      end
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    declared_domains = Map.new(domains, &{declaration_module!(&1), &1})
    domain_names = Enum.uniq(Map.keys(memberships) ++ Map.keys(declared_domains))

    {domain_fragments, early_fragments} = Enum.split_with(fragments, &(&1.scope == :domain))

    {types, other} =
      Enum.split_with(
        other,
        &(&1.name == "typed_struct" or is_map_key(@type_declarations, &1.name))
      )

    {reactors, supporting} = Enum.split_with(other, &(&1.name == "reactor"))

    {embedded, persisted} = Enum.split_with(resources, & &1.embedded?)

    early_modules =
      Enum.map(types, &{&1, emit_named_type(&1, config)}) ++
        Enum.map(early_fragments, &{&1.node, &1.form}) ++
        Enum.map(supporting, &{&1, emit_other(&1, config)}) ++
        Enum.map(embedded, &{&1.node, &1.form})

    reactor_modules = Enum.map(reactors, &{&1, emit_other(&1, config)})

    ordered_early = order_modules(early_modules, &compile_dependencies/3, :types)

    validate_subtype_hierarchy!(early_modules)

    domain_sources =
      resources
      |> Enum.filter(&match?({_, :generated}, &1.domain))
      |> Map.new(fn %{domain_node: node, domain: {domain, _}} -> {domain, node} end)

    domains =
      Enum.map(Enum.sort(domain_names), fn name ->
        declaration = declared_domains[name]
        node = declaration || Map.fetch!(domain_sources, name)
        {node, emit_domain(name, declaration, Map.get(memberships, name, []), config)}
      end)

    modules =
      ordered_early ++
        Enum.map(persisted, &{&1.node, &1.form}) ++
        Enum.map(domain_fragments, &{&1.node, &1.form}) ++
        domains

    order_read_query_modules(modules, ordered_early, resources, config.fragments) ++
      order_modules(reactor_modules, &reactor_dependencies/3, :reactors)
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
        "expected 'fragment ModuleName for resource|domain|signals do ... end'"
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
    %{module: module, node: node, sections: {scope, options, _, _, _}} = fragment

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
            nil ->
              config

            %{sections: {^scope, _, _, _, _}} = attached ->
              emit_fragment(attached, by_module, config, [module | path])

            _ ->
              error!(node, "#{inspect(child)} is not a #{scope} fragment")
          end
        end)

      {options, statements, extensions} = emit_prepared_sections(fragment.sections, config)
      {expanded_attachments, options} = Keyword.pop(options, :fragments, [])

      if module in expanded_attachments do
        error!(
          node,
          "circular fragment attachment through a compiled fragment: #{inspect(module)}"
        )
      end

      inherited = Declarations.inherited_extensions(scope, expanded_attachments, config.fragments)
      options = with_extensions(options, extensions ++ inherited)
      body = [use(Spark.Dsl.Fragment, options, []) | statements] ++ fragment_metadata(attachments)
      form = block(:defmodule, [module], body)

      fragment = %{
        node: node,
        scope: scope,
        form: form,
        options: options,
        extensions: Declarations.fragment_extensions(scope, options),
        attachments: attachments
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

  defp emit_named_type(%Node{name: "typed_struct"} = node, config),
    do: emit_other(node, config)

  defp emit_named_type(node, config), do: emit_type(node, config)

  defp order_modules(modules, dependencies_for, kind) do
    names = MapSet.new(modules, fn {_node, {:defmodule, _, [name, _]}} -> name end)

    dependencies =
      Enum.map(modules, fn {node, {:defmodule, _, [name, [do: body]]} = form} ->
        {node, form, name, dependencies_for.(name, body, names)}
      end)

    emit_in_dependency_order(dependencies, MapSet.new(), kind)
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

  # A read query in the DSL is prepared while its owning module compiles.
  # Both the queried resource and its domain need to be available at that point.
  defp order_read_query_modules(modules, early_modules, resources, fragments) do
    bodies = Map.new(modules, fn {_node, {:defmodule, _, [name, [do: body]]}} -> {name, body} end)
    queries = Map.new(bodies, fn {name, body} -> {name, read_query_targets(body, name)} end)

    if Enum.all?(queries, fn {_name, targets} -> targets == [] end) do
      modules
    else
      early = MapSet.new(early_modules, fn {_node, {:defmodule, _, [name, _]}} -> name end)

      domains =
        Map.new(resources, fn %{node: node, domain: {domain, _}} ->
          {declaration_module!(node), domain}
        end)

      order_modules(
        modules,
        fn name, body, names ->
          attachments = module_fragments(body)
          interfaces = domain_interface_dependencies(body, attachments, fragments)
          dependencies = referenced_modules(attachments ++ interfaces, names)

          # Query ordering can also move a resource before one of its types.
          dependencies =
            if MapSet.member?(early, name) || Map.has_key?(domains, name),
              do: MapSet.union(dependencies, compile_dependencies(name, body, early)),
              else: dependencies

          targets =
            Enum.flat_map(queries[name], &query_dependencies(&1, bodies, fragments, domains))

          MapSet.union(dependencies, MapSet.intersection(names, MapSet.new(targets)))
        end,
        :read_queries
      )
    end
  end

  defp query_dependencies({:query, resource, domain, prepare?}, _bodies, _fragments, domains) do
    # Read preparation can consult the explicit domain and the resource's domain.
    if prepare?, do: [resource, domain, domains[resource]], else: [resource]
  end

  defp query_dependencies({:aggregate, source, target, prepare?}, bodies, fragments, domains) do
    path = List.wrap(target)

    {related, resources} =
      case path do
        [module] when is_atom(module) ->
          if Map.has_key?(domains, module) || Ash.Resource.Info.resource?(module) do
            {module, [module]}
          else
            query_path_resources(source, path, bodies, fragments)
          end

        _ ->
          query_path_resources(source, path, bodies, fragments)
      end

    if related && prepare?,
      do: [query_resource_domain(related, domains) | resources],
      else: resources
  end

  defp query_path_resources(source, path, bodies, fragments) do
    Enum.reduce_while(path, {source, [source]}, fn name, {source, resources} ->
      case query_relationship(source, name, bodies, fragments) do
        nil -> {:halt, {nil, resources}}
        destination -> {:cont, {destination, [destination | resources]}}
      end
    end)
  end

  defp query_resource_domain(resource, domains) do
    case Map.fetch(domains, resource) do
      {:ok, domain} -> domain
      :error -> if Ash.Resource.Info.resource?(resource), do: Ash.Resource.Info.domain(resource)
    end
  end

  defp query_relationship(source, name, bodies, fragments) do
    case Map.fetch(bodies, source) do
      {:ok, {:__block__, _, entries} = body} ->
        attachments =
          case fragments do
            %{^source => fragment} -> fragment.attachments
            _ -> module_fragments(body)
          end

        query_relationship_destination(entries, name, source) ||
          Enum.find_value(attachments, &query_relationship(&1, name, bodies, fragments))

      _ ->
        cond do
          Ash.Resource.Info.resource?(source) ->
            relationship = Ash.Resource.Info.relationship(source, name)
            relationship && relationship.destination

          Declarations.loaded_fragment?(source, Ash.Resource) ->
            relationship = Ash.Resource.Info.relationship(source.spark_dsl_config(), name)
            relationship && relationship.destination

          true ->
            nil
        end
    end
  end

  defp query_relationship_destination(entries, name, source) do
    Enum.find_value(entries, fn
      {:relationships, _, args} ->
        Enum.find_value(block_entries(args), fn
          {kind, _, [relationship, destination | _]}
          when kind in [:has_one, :has_many, :belongs_to, :many_to_many] and
                 is_atom(relationship) ->
            if name == relationship || name == Atom.to_string(relationship) do
              {resource, _domain} = read_query_source(destination, source)
              resource
            end

          _ ->
            nil
        end)

      _ ->
        nil
    end)
  end

  defp module_fragments({:__block__, _, [{:use, _, [_host, options]} | _]})
       when is_list(options),
       do: List.wrap(options[:fragments])

  defp module_fragments(_body), do: []

  defp domain_interface_dependencies(
         {:__block__, _, [{:use, _, [Ash.Domain | _]} | body]},
         attachments,
         fragments
       ) do
    domain_interface_resources(body) ++
      Enum.flat_map(attachments, &fragment_interface_resources(&1, fragments))
  end

  defp domain_interface_dependencies(_body, _attachments, _fragments), do: []

  # Registrations can refer forward to resources. Defining code interfaces
  # needs the referenced resource's compiled actions and calculations.
  defp domain_interface_resources(body) do
    for {:resources, _, args} <- body,
        {:resource, _, [resource | args]} <- block_entries(args),
        Enum.any?(
          block_entries(args),
          &match?({kind, _, _} when kind in [:define, :define_calculation], &1)
        ),
        do: resource
  end

  defp fragment_interface_resources(module, fragments) do
    case fragments do
      %{^module => %{form: {:defmodule, _, [_, [do: {:__block__, _, body}]]}}} ->
        domain_interface_resources(body)

      _ ->
        if Declarations.loaded_fragment?(module, Ash.Domain) do
          for %{resource: resource, definitions: [_ | _]} <-
                Ash.Domain.Info.resource_references(module.spark_dsl_config()),
              do: resource
        else
          []
        end
    end
  end

  defp read_query_targets(body, owner) do
    {_body, targets} =
      Macro.prewalk(body, [], fn
        {{:., _, [Ash.Query, function]}, _, [_ | arguments]} = node, targets ->
          if Expression.query_function?(function) do
            {resource, domain} = read_query_source(node, owner)
            aggregates = query_aggregate_targets(function, resource, arguments)
            {node, [{:query, resource, domain, function == :for_read} | aggregates ++ targets]}
          else
            {node, targets}
          end

        node, targets ->
          {node, targets}
      end)

    targets
  end

  defp query_aggregate_targets(:aggregate, resource, [_name, _kind, target | options]),
    do: [query_aggregate_target(resource, target, List.first(options, []))]

  defp query_aggregate_targets(:build, resource, arguments) do
    for {:aggregate, {:{}, _, [_name, _kind, target | opts]}} <- List.wrap(List.last(arguments)),
        do: query_aggregate_target(resource, target, List.first(opts, []))
  end

  defp query_aggregate_targets(_function, _resource, _arguments), do: []

  defp query_aggregate_target(resource, target, options) do
    query = if is_list(options) && Keyword.keyword?(options), do: options[:query]
    {:aggregate, resource, target, is_nil(query) || is_list(query)}
  end

  defp read_query_source(
         {:__block__, _,
          [{:require, _, [Ash.Query]}, {{:., _, [Ash.Query, :filter]}, _, _} = query]},
         owner
       ),
       do: read_query_source(query, owner)

  defp read_query_source({{:., _, [Ash.Query, function]}, _, [source | arguments]} = query, owner) do
    if Expression.query_function?(function),
      do: read_query_source(source, function, arguments, owner),
      else: {query, nil}
  end

  defp read_query_source({:__MODULE__, _, _}, owner), do: {owner, nil}
  defp read_query_source(resource, _owner), do: {resource, nil}

  defp read_query_source(source, function, arguments, owner) do
    {resource, domain} = read_query_source(source, owner)

    domain =
      case {function, arguments} do
        {:build, [explicit_domain, _options]} -> explicit_domain || domain
        {:set_domain, [explicit_domain]} -> explicit_domain
        {:new, [options]} -> domain || read_query_domain(options)
        {:for_read, [_action, _inputs, options]} -> domain || read_query_domain(options)
        _ -> domain
      end

    {resource, domain}
  end

  defp read_query_domain(options) when is_list(options) do
    if Keyword.keyword?(options), do: options[:domain]
  end

  defp read_query_domain(_options), do: nil

  defp reactor_dependencies(_name, body, names) do
    {_body, dependencies} =
      Macro.prewalk(body, MapSet.new(), fn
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

  defp dependency_error(:read_queries, cycle),
    do: "cannot order resources with compile-time read queries: #{cycle}"

  defp dependency_error(:reactors, cycle),
    do: "cannot order dependent Reactors: #{cycle}; check compose and recurse references"

  defp emit_type(node, config) do
    {module, required, schema} = Map.fetch!(@type_declarations, node.name)
    options = Declarations.type_options!(node, required, Keyword.keys(schema), config.bindings)

    declaration = block(:defmodule, [declaration_module!(node)], [use(module, options, [])])

    if config.check_declarations? && node.name == "new_type" do
      {name, meta, arguments} = declaration

      {name,
       Keyword.put(
         meta,
         :spark_diagnostics,
         Types.diagnostics(node, [:new_type], config.catalogs.types)
       ), arguments}
    else
      declaration
    end
  end

  defp emit_other(declaration, config) do
    {scope, module} = Map.fetch!(@other_declarations, declaration.name)
    {options, statements, extensions} = emit_sections(scope, declaration.children, config, [])

    block(:defmodule, [declaration_module!(declaration)], [
      use(module, options, extensions) | statements
    ])
  end

  defp emit_domain(name, declaration, resources, config) do
    nodes = if declaration, do: declaration.children, else: []
    {options, body, extensions} = emit_sections(:domain, nodes, config, [])
    body = register_resources(body, resources, List.wrap(options[:fragments]))
    block(:defmodule, [name], [use(Ash.Domain, options, extensions) | body])
  end

  defp emit_resource(resource, config) do
    nodes = unwrap_sections!(:resource, resource.children, config)
    {directives, nodes} = Enum.split_with(nodes, &(&1.name in ["domain", "storage"]))
    {directives, duplicate_errors} = resource_directives(directives, config.check_declarations?)
    {storage, storage_errors} = storage_options(directives, config.check_declarations?)

    {options, body, extensions} =
      :resource
      |> prepare_unwrapped_sections(nodes, config, storage)
      |> emit_prepared_sections(config)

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
    form = block(:defmodule, [declaration_module!(resource)], [resource_use | body])

    %{
      node: resource,
      domain_node: domain_node,
      form: form,
      domain: domain_info,
      embedded?: embedded?
    }
  end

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
    storage = if match?({:symbol, _}, storage), do: elem(storage, 1), else: storage

    case Map.fetch(@storage, storage) do
      {:ok, data_layer} ->
        [data_layer: data_layer]

      :error ->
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

  defp inferred_registrations(resources, []), do: Enum.map(resources, &call(:resource, [&1]))

  defp inferred_registrations(resources, fragments) do
    # The fragment may be declared in this generation batch, so inspect it when the
    # generated domain compiles. A bare registration would take precedence over
    # the fragment's namespace when Ash merges resource references.
    Enum.map(resources, fn resource ->
      quote do
        if !Enum.any?(unquote(fragments), fn fragment ->
             unquote(resource) in Ash.Domain.Info.resources(fragment.spark_dsl_config())
           end) do
          resource(unquote(resource))
        end
      end
    end)
  end

  defp emit_sections(scope, nodes, config, options) do
    scope
    |> prepare_sections(nodes, config, options)
    |> emit_prepared_sections(config)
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

    {declarations, options, diagnostics} =
      Declarations.prepare(
        scope,
        declarations,
        config.bindings,
        options,
        config.check_declarations?
      )

    {scope, options, declarations, custom, diagnostics}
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

  defp emit_prepared_sections({scope, options, declarations, custom, diagnostics}, config) do
    sections = config.sections

    {extensions, custom_body} =
      Enum.map(custom, fn node ->
        {module, function} = Map.fetch!(sections, {scope, node.name})

        apply(module, function, [node])
      end)
      |> Enum.unzip()

    extensions = Enum.uniq(Enum.reject(extensions, &is_nil/1))
    {schema_nodes, quoted_body} = Enum.split_with(custom_body, &match?(%Node{}, &1))

    {options, body} =
      Declarations.emit(scope, declarations ++ schema_nodes, config, options, extensions)

    {options, prepend_diagnostics(body ++ quoted_body, diagnostics), extensions}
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
