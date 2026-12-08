# Ash Spark syntax highlighting

This local, declarative extension highlights `.spark` files and supplies comment
toggling, bracket matching, auto-closing pairs, and indentation for `do … end`
blocks. Press Enter after an open `do` to insert an indented line and its matching
`end`. Inside strings and sigils, Enter leaves block keywords as literal text.
The language server publishes compiler errors and warnings.

## Preview from the checkout

Open the Ash checkout in VS Code or Cursor and select **Ash Spark: Preview
syntax highlighting** in **Run and Debug**. The Extension Development Host
loads the grammar from this checkout and opens the CommentLike example.
This preview works before installing a VSIX.

## Package and install

In **Tasks: Run Task**, choose
**Ash Spark: Package and install syntax highlighting**, then select your editor.
You can also open `ash-spark.code-workspace` to use the same tasks.
Use **Ash Spark: Package syntax highlighting** to generate the local VSIX alone.
The same build works from a terminal in this directory.

```sh
python3 package_vsix.py
```

The packager includes the shared Rust block matcher when the
`wasm32-unknown-unknown` target is available. Cursor and VS Code use it for
Enter-after-`do` in both Ash and Rash workspaces. WebAssembly runs inside the
extension, with no Rust installation needed on the editor machine. Checkout
previews and packages built without the target use the JavaScript matcher.
The shared lexer still recognizes comments, strings, sigils, and templates.
The Rust core also encodes outgoing LSP frames, decodes frames split across stdio
reads, and handles UTF-16 document positions. For Ash, it maps compiler diagnostics to editor ranges,
converts completion positions to the compiler’s UTF-8 byte offsets, and preserves
existing parentheses and separators when applying a suggestion. The bridge uses it to forward edits to project servers that
request incremental synchronization. Mix supplies Ash diagnostics, candidates,
and hover documentation from the project’s installed DSL schemas. Rash supplies
these features through its Rust server using the same compiler as `spark_file!`.

To require the Rust core in a package, run the following from this directory.

```sh
rustup target add wasm32-unknown-unknown
python3 package_vsix.py --rust-editor
```

To package and install from a terminal, select the editor when running the
packager. It checks PATH first and can also find the bundled editor command in
the standard macOS Applications folders.

```sh
python3 package_vsix.py --install code
python3 package_vsix.py --install cursor
```

The **Extensions: Install from VSIX…** command in either editor can also install
the generated file directly.

Open the Ash repository's `test/spark_file/fixtures/comment_like.spark` to see
resources, actions, relationship names, and multiline policy expressions.

## Compiler diagnostics

In `signal_in(module, signal)`, completion offers signal modules and then names
from the selected module, including attached fragments. Unknown modules and
signal names are underlined in policies.
`accessing_from(resource, relationship)` completes relationships from the
named resource. `just_created_with_action(action)` completes create actions
in the policy's resource scope. Invalid references are underlined at the
offending argument. `relating_to_actor` suggests only `belongs_to` relationships
and flags references to other relationship types. Unknown relationships in
`changing_relationship` and `changing_relationships` are also underlined.
`selecting` and `loading` complete field names. In a `loading` path, candidates
follow relationships and embedded resource attributes. The editor underlines
an unknown segment at its value.
The validation and guard helper `action_is(...)` completes resource action
names, including generated defaults and actions from fragments. In a shared
fragment, completion includes the resources that use it. The editor underlines
an action name that none of those resources defines.
Policy selectors `action`, `action_type`, and `resource` also offer candidates
in their single-value and list forms. An invalid `action_type` entry is
underlined at its value.
Domain policies use the domain's explicit, inferred, and inherited resource
registrations for action-name completion. A `resource(...)` condition narrows
that scope. Unknown action names are underlined in the policy.

Signal mappings complete their keys and values in both keyword and tuple
form. Errors in `previous(...)` point to the field name, or to the helper if
the action cannot use it.

Hover shows Ash expression function signatures and documentation, including
functions available through a relationship path or the active data layer.
Nested calls retain their own hover information inside typed arguments.

Expression completion uses the types of preceding arguments, including
explicit `ref(...)` and `atomic_ref(...)` calls and parent fields. Dotted function calls use the related
resource for local fields and the surrounding query for `parent(...)`.

Aggregate result types drive suggestions in expressions and typed
`get_by` arguments. For example, a boolean option offers an `exists` aggregate
or a `first` aggregate over a boolean field.

Generated `belongs_to` foreign keys, such as `author_id`, appear in
expression and `ref(...)` completion with their Ash field type.

Temporal resources offer their period and recording timestamp in field
completion, including when Ash generates the attributes. For example,
`range_overlaps(...)` offers the period as a range argument.

An inferred domain, signal struct, or signal index must have its own module
name. Spark reports a conflicting name on the corresponding `domain` reference
or module declaration. During compilation, Ash checks that a resource which
generates an `Inspect` implementation can use that module name. Ash also checks
generated code-interface namespaces against the other module declarations.

In a trusted workspace, the editor checks `.spark` files when opened and as you
edit, including changes you have yet to save. The language server runs `mix ash.spark.diagnostics` in the nearest Mix
project, using that project's Spark source globs, extension registrations, and
bindings. The active DSL schema determines which declarations and options
belong in each block. When AshGraphql is registered as a project extension,
its providers supply the `graphql` sections in resources and domains.
With `AshPostgres.DataLayer` registered, a `postgres do` section selects it
and enables completion for its native options and declarations.
When no extension supplies the section, the editor flags `graphql` at its name
and the generator reports the same error. If the source selects a provider,
completion uses that provider's schema, including providers selected through
attached fragments. Build project dependencies first so Mix can load Ash and the host
modules used by the DSL. Set `ashSpark.mixPath` to the absolute path to Mix when the editor cannot find it on PATH, then reload the window. In a multi-folder
workspace, you can set this separately in each folder's settings.
For a third-party Spark DSL, add the dependency to the Mix project and
register its provider module in project configuration.

    config :ash, :spark_file_extensions,
      resource: [MySearch.Resource, AshGraphql.Resource, AshPostgres.DataLayer],
      domain: [AshGraphql.Domain]

A section or entity supplied by the provider can select it directly in a
resource. Completion and hover use the section descriptions, options, and
value types supplied by the active schema. The compiler and the editor read
the same project configuration.
Explicit `use_options` entries suggest registered extensions and built-in
providers for their host role. For example, `data_layer:` offers data layers,
and `authorizers:` offers authorizers. Selecting an adapter with an unavailable
dependency reports its name on the adapter reference. Unavailable modules and
modules that cannot serve the selected role are underlined individually.
Other valid providers in the option still supply their DSL schemas.

The server runs Mix non-interactively. When Mix cannot find Hex and Hex is
already installed under `~/.mix/archives`, it retries with that archive path.
Compiler startup failures appear in the **Ash Spark** output channel.

The server continues checking other files when a document has a parser or DSL
error. Independent files still get native Ash errors and warnings, plus
completion for expression functions from their data layers. This also works
when independent resources share the same inferred domain. When Ash's compiler
identifies a failing module, the server retries independent modules, including
those in the same file. Native checks for declarations that depend on the
failing module resume after the failure is fixed. A malformed module header
leaves sibling declarations available for DSL checks. The server reports independent DSL errors together, including bad
resource directives, unknown use options, unknown sections, ambiguous
extensions, unbound implementations, and invalid static literals.
Unknown declarations and inline options are underlined at their source. When the Ash type is known, unknown constraint keys
are also underlined. Completion and diagnostics follow array `items`, typed
fields in maps, keywords, tuples, and structs, union arms, and range bounds.
For example, a map field declared with `type: :string` suggests `min_length`
and `trim?` inside that field's `constraints`, even when its
`type:` is written later in the same list. Type names also complete inside
nested `{:array, ...}` declarations.
Constraint checks and suggestions also follow `new_type` declarations through
other Spark files before the generated Elixir modules are compiled.
Once these checks pass, Ash compiler errors and
warnings point to the affected Spark entry when the compiler provides a
location, or to the originating declaration otherwise.
The language server also reports unresolved functions, fields, and relationships in
expression calculations, resource base filters, read filters, relationship
filters, aggregate filters, upsert conditions, policy expressions, and
expressions supplied to action behavior helpers. This includes changes,
validations, and preparations declared in reusable pipelines, guards on
`pipe_through` calls, and policies supplied through resource and domain
fragments. Inside a reusable pipeline, argument completion offers the
arguments shared by the actions that run the current step. For example, a
read action can supply arguments to preparations and validations.
Functions registered in the project's `:ash, :custom_expressions` configuration appear
in expression completion. The editor also completes functions from the selected
data layer once Ash has compiled the resource for diagnostics. For example,
AshPostgres offers `ilike(...)` and, when the configured repo enables `pg_trgm`,
`trigram_similarity(...)`. Relationship expressions use the target resource’s
data layer. If a fragment replaces a resource's base filter,
the native override warning points to the fragment's `base_filter` declaration.
Diagnostics compile the modules in a separate Mix process without writing
generated source files into the project.

## Other Spark hosts

In a trusted project, put `spark-lsp.json` next to the sources to use the
language server supplied by that project:

```json
{
  "command": "./bin/my-spark-server",
  "args": ["--stdio"],
  "languageId": "spark"
}
```

The command runs from the directory containing the manifest. It must speak
the Language Server Protocol over stdin and stdout. `args` defaults to an
empty array and `languageId` defaults to `spark`.

The nearest `spark-lsp.json` or `mix.exs` selects the host for each file.
A manifest takes precedence when both are in the same directory. The same
discovery works in Cursor, VS Code, and Grok Build when they use the bundled
language server. Reload the editor after changing the manifest. The host
supplies diagnostics and completion items for its own schemas and extensions.
The bridge supports standard UTF-16 positions, document synchronization,
published diagnostics, completion, and hover. Run `node --test tools/spark-vscode/check_project_lsp.cjs`
to exercise the bridge with a non-Ash language server.

## Grok Build

The checkout registers the same language server in `.grok/lsp.json`.
Start Grok Build at the root of a trusted Ash checkout with Node.js and Mix on
PATH and `GROK_LSP_TOOLS=1`. The setup guide provides a patch that preserves
first-edit diagnostics while Grok starts its language server.

To enable the Rust language server utilities from the checkout, build the
WebAssembly package and extract its core next to the bridge. Run these
commands from the checkout root.

```sh
spark_vsix=$(python3 tools/spark-vscode/package_vsix.py --rust-editor)
unzip -p "$spark_vsix" extension/spark-editor-core.wasm > tools/spark-vscode/spark-editor-core.wasm
```

Grok Build compiles its grammar bundle into the binary. To add Spark
highlighting to a local source build, see `tools/spark-grok/README.md` in the
Ash checkout. The VS Code and Cursor extension supplies syntax highlighting, completion,
and the `do … end` editing command.

## Declaration style

Use `do` and `end` for module and section blocks. Braces delimit tuple and map values.

Spark follows the layout used in Ash resources. Sections, DSL entities, and
block options use bare syntax. Calls used as argument values keep their
parentheses, as in `validate present(:title)` or `change relate_actor(:user)`.
A zero-argument helper such as `timestamps()` keeps its parentheses. Active
extensions use the same bare declarations and `do`/`end` blocks.
Write `use_options`, `enum`, and `new_type` options as inline keywords or
inside a block. For example, use `new_type MyApp.Title subtype_of: :string`
or put `subtype_of :string` inside its block.
The editor underlines invalid literal `use_options` values using the selected
Ash or Reactor host's schema.

Use Ash expressions, changes, validations, preparations, and policy checks to
describe resource behavior. Keep application logic and programmatic query
construction in reusable host implementations. For example, an application can
bind `normalize_title` to `&MyApp.Posts.normalize_title/1` in
`:spark_file_bindings` and call it through a built-in change:

```spark
change update_change(:title, implementation(normalize_title))
```

Ash's built-in `matches` check accepts a named callback with two arguments,
the actor and the request context.

```spark
authorize_if matches("actor is an editor", implementation(actor_is_editor))
```

## Register application behavior

Register the names that resource authors can call in the host application's
Mix configuration. Each registration identifies the native Ash implementation
and its argument schema. Schema keys are used in order for positional
arguments. Callers can also supply them by name.

```elixir
config :ash, :spark_file_behaviors,
  policy_check: [
    actor_is_admin: [implementation: MyApp.Checks.ActorIsAdmin]
  ],
  validation: [
    valid_tax_id: [
      implementation: MyApp.Validations.ValidTaxId,
      arguments: [field: [type: :atom, required: true]]
    ]
  ],
  change: [
    normalize_title: [
      implementation: MyApp.Changes.NormalizeTitle,
      arguments: [field: [type: :atom, required: true]]
    ]
  ],
  preparation: [
    with_title: [
      implementation: MyApp.Preparations.WithTitle,
      arguments: [title: [type: :string, required: true]]
    ]
  ],
  calculation: [
    display_label: [
      implementation: MyApp.Calculations.DisplayLabel,
      arguments: [text: [type: :string, required: true]]
    ]
  ],
  action_implementation: [
    greeting: [
      implementation: MyApp.Actions.Greeting,
      arguments: [prefix: [type: :string, required: true]]
    ]
  ]
```

```spark
policy always() do
  authorize_if actor_is_admin()
end

create :publish do
  validate valid_tax_id(:tax_id)
  change normalize_title(:title)
end

read :examples do
  prepare with_title("Example")
end

calculate :label, :string, display_label("Post")

action :greet, :string do
  argument :name, :string, allow_nil?: false
  run greeting("Hi ")
end
```

The implementation receives the checked arguments as ordinary Ash options.
Names are scoped to their behavior kind. Registrations that conflict with
Ash built-ins fail, and the editor suggests names and schema values in the
corresponding declaration.

A registered calculation can also supply the implementation of a query-local
calculation. A registered custom aggregate can supply the `implementation:`
option when its data layer supports custom aggregates.

```spark
read :labeled do
  prepare build(calculate: {:label, :string, display_label("Post")})
end
```

Interface `default_options [query: [...]]` can use the same registered
calculations and custom aggregates as `prepare build(...)`. The editor
completes the implementation and its registered arguments in either form.
Arguments whose schema accepts an Ash expression can use `expr(...)`.
For instance, a change that accepts a filter expression can be called
as `change only_where(expr(state == :ready))`. Spark lowers the expression
through Ash and validates the resulting value against the registered schema.

An Ash extension can expose helpers by exporting `spark_file_behaviors/0`
with the same registration format. These helpers are available only where
the extension is active, including through attached fragments. Set a
registration's `qualifier` to the module that provides its qualified spelling.
If active providers register the same helper name for the same behavior, the
editor flags the resource or fragment that activated them. Unrelated helpers
and their arguments remain available in completion.
For AshStateMachine, register the opt-in `Ash.SparkFile.StateMachine`
adapter under `:resource` in `:spark_file_extensions`. A `state_machine do`
block selects the provider and enables `transition_state(...)` and
`next_state(...)`. The block can live in the resource or an attached resource fragment.
Completion offers the declared targets for the current action. For a resource-wide
change or a pipeline step, it offers targets shared by all effective callers.
Action selectors in `where` guards can rule out a caller. The editor underlines an
unknown state or a state that an applicable action cannot target.

A helper registration can name an `editor` module that exports
`spark_file_argument_values/2`. It receives the argument key and a map with
the current resource declaration, the declaration path to the cursor, and
project declarations. The map also provides a `shared_change_callers` function.
It returns the resource declaration and action metadata for each action that
can run a resource-wide change or pipeline step at that cursor. The editor
callback returns a list of literal values, including
`{:symbol, name}` for atoms from source buffers. An active resource extension can
also export `spark_file_diagnostics/3` to report diagnostics from compiled
resource metadata. It receives the resource module, generated-line source
entries, and the generated file name. The StateMachine adapter uses both
hooks.

A registered helper can also take an explicit host callback. For example, a
change registered as `format_title` with a `formatter` argument of type
`{:fun, 1}` can use `change format_title(:title, formatter: implementation(uppercase_title))`.
Bind `uppercase_title` to a remote capture in `:spark_file_bindings`. Completion
inside `implementation(...)` uses the registered argument type.

An active extension can offer the same calls on its own declarations. Spark
reads the expected Ash behavior from the extension's option schema, whether
the value appears as an entity argument, an inline keyword, or a block option.

An extension can also declare its own behavior module in a
`{:spark_behaviour, MyLibrary.Formatter}` option. Register implementations
under that module as the key in `:spark_file_behaviors`.

```elixir
config :ash, :spark_file_behaviors,
  [{MyLibrary.Formatter, [
    with_prefix: [
      implementation: MyApp.Formatters.Prefix,
      arguments: [prefix: [type: :string, required: true]]
    ]
  ]}]
```

An option whose schema expects that behavior can then use
`title with_prefix("Draft: ")`. When the extension becomes active, Spark
reports any registered names that collide with its schema's built-in helpers.
Completion continues to offer the native built-in.

When an extension schema declares behaviors inside a map or tuple, each
nested slot resolves and completes its own helper. For example, a tuple of
a validation and a change can use
`{valid_tax_id(:tax_id), normalize_title(:title)}`. If a slot accepts either
behavior, Spark resolves the helper by name and completes its arguments.
When both behaviors offer the same name, use the registered qualifier or an
explicit `implementation(name)` reference.

Register module implementations for `manual` under `manual_read`, `manual_create`,
`manual_update`, `manual_destroy`, or `manual_relationship`. The surrounding
action or relationship determines which kind Spark looks up. For example, register
a `search_index` implementation under `manual_read` with a string argument, then
call it from a read action.

```spark
read :search do
  manual search_index("posts")
end
```

Register a `custom_aggregate` with the callback module required by the project's
data layer. The registered call supplies the implementation options.

```spark
custom :author_names, :authors, :string do
  implementation join_names(", ")
end
```

The same registration works in the `implementation:` option of an inline Ash
expression.

```spark
expr(custom_aggregate(authors, type: :string, implementation: join_names(", ")))
```

## Ash examples

For an Ash attribute, either write `attribute :title, :string, public?: true`
or write `attribute :title, :string do` and place the options inside the block.
Short-form attributes, typed struct fields, and action metadata also use
these forms. For example, `uuid_v7_primary_key :id, constraints: [strict?: true]`
offers UUIDv7 constraints without an explicit type.
Relationships and arguments use the same forms, for example
`belongs_to :author, MyApp.User, allow_nil?: false` and
`argument :limit, :integer, default: 10`.
Action declarations follow the same rule, as in
`action :preview, :string, public?: false`.
Calculations and identities also use bare declarations, while `expr(...)`
keeps its parentheses.

```spark
calculations do
  calculate :display_title, :string, expr(title <> arg(:suffix)) do
    public? true
    argument :suffix, :string, default: ""
  end
end

identities do
  identity :unique_title, [:title]
end
```

Action steps and policy declarations also use bare syntax. Their checks,
changes, validations, and preparations use parentheses on helper calls.

```spark
create :publish do
  validate present(:title), where: [changing(:title)]
  change relate_actor(:author)
end

policy action_type(:read) do
  forbid_unless actor_present()
  authorize_if relates_to_actor_via(:author)
end
```

Resource aggregates use the same style. Use an atom for a single relationship
or a list for a path. Each join filter specifies its own path and expression.

```spark
aggregates do
  count :comment_count, :comments, public?: true

  first :first_active_author, [:comments, :author], :name do
    join_filter [:comments], expr(visible?)
    filter expr(active?)
    sort [:name]
  end
end
```

Pipelines and signals use the same declaration style, for example
`pipeline :stamp do`, `pipe_through [:stamp]`, and
`emit MyApp.Events, :published, fields: [article_id: :id]`.
The editor suggests pipeline names from the resource and its attached fragments
and omits names already in the current list. In an action declared in a resource
fragment, it suggests names available on every known Spark resource that attaches
the fragment. For a missing pipeline in a shared action, the diagnostic names
the resource that needs it and underlines the name or the constant that supplies
it. When the resource's declarations are available,
`increment(...)` underlines unknown attributes and attributes whose type
cannot be incremented, even in an unused pipeline.
Built-in validations such as `present`, `confirm`, `one_of`, `string_length`,
`byte_size`, and `match` use action arguments on read and generic actions.
On write actions they also accept resource attributes. The editor completes
those inputs and warns on unknown names in nested validations and `where`
guards. `changing` checks attributes and relationships.
In a pipeline, completion offers names every known caller can supply.
Resource-wide validations use `on` and action guards such as
`action_is(:search)` to select the applicable actions. The argument-only
helpers `argument_equals`, `argument_does_not_equal`, and `argument_in`
suggest arguments shared by the applicable actions. If an action lacks the
referenced argument, the warning names that action and underlines the argument.
The same action scoping applies to validation guards on shared changes and
preparations. Diagnostics follow the order of the `where` list. An
`action_is` guard can prevent later conditions from running, and earlier
conditions still receive feedback. Completion inside a guard uses the
conditions that precede the cursor. Completion in the behavior itself uses
the full guard list. Pipeline invocation guards run before the guards on the
pipeline's steps.
When a resource and an attached fragment declare the same pipeline, the warning
points to the later declaration. For a pipeline supplied by a compiled
fragment, it points to the Spark attachment that brought in the fragment.
For signal emitters and listeners, the editor suggests signal modules and then the
events from the selected module and its fragments. It underlines unknown event
names when the module's declarations are available. An `emit` suggests the
selected signal's phase and underlines a mismatched phase value. If the signal
uses a non-default phase, the editor flags an `emit` that omits it. In `emit` payload mappings,
completion uses the selected signal's arguments for keys and resource
attributes for the source side of `fields` mappings. In `values`, completion
offers finite choices from the selected argument's type and constraints,
including array elements. On update and destroy
actions, `emit` values support `previous(:field)` to use the attribute's
pre-action value. Completion offers the helper and resource attributes there.
In listener mappings, such as `on :renamed, :record, inputs: [title: :new_title]`,
completion uses action inputs, read arguments, or resource attributes for keys
and the selected signal's fields for values, including Ash's built-in
`:signal_id`. Completion also reads actions supplied by compiled resource
fragments. A listener in a shared fragment suggests mapping keys that work
in every resource that attaches it. Hover shows the type and description of
the signal field or of the attribute or action argument on the resource side.
A shorthand mapping shows both declarations when available. For generic actions,
emit field completion and hover use the declared result type, including typed
structs and maps with declared fields. A source field absent from that
declaration receives a warning. Open-ended maps can supply fields from host code.
Native emit and listener mapping warnings underline the offending
key or field, including in resource fragments. Once the listener action is
known, completion suggests the options Ash accepts for that action type.
Generic actions offer `argument` and `batch?`, create actions offer `inputs`,
and update and destroy actions also offer lookup options.
Generated signal structs are available in type completion. For example,
a generic listener configured with `batch?: true` can declare its argument as
`{:array, MyApp.Events.Renamed}`. Spark orders the signal module before
typed structs and other declarations that use the generated type.

Read filters, pagination, and PubSub declarations use bare syntax such as
`filter expr(title == ^arg(:title))`, `pagination keyset?: true, required?: false`,
and `publish :create, ["created", :id]`. In a publication, completion suggests
read and write actions for named publications, topic fields, transform
calculations, and actions of the selected type in `publish_all` exclusions.
Reads can publish notifications returned by a named host hook. `publish_all`
selects a create, update, or destroy action type. PubSub warnings underline an unknown
action, calculation, or topic field, and exclusions that cannot match the
publication’s action type. On a typed publication, completion also
suggests constraints for the declared `returns` type.

A calculation inside `prepare build(calculate: ...)` or a code-interface
default query uses the same built-in helpers as a `calculations` block.
For example, `concat([:title, :subtitle], " - ")` completes resource field
names. It underlines an unknown or invalid field at its value, underlines a
single value where a field list is required, and reports a wrong argument
count on the helper name.

In query preparations and code-interface default queries, `deselect:` warns
on an unknown attribute at its value. Ash ignores unknown names in
`deselect:` when running the query.
Diagnostics inside `prepare build(...)` point to the offending option's own
field, including repeated `filter:`, `sort:`, and `load:` options.
For `sort_input: "title,-titel"`, the editor underlines `titel` inside the string.
Completion inside quoted sort input offers public sortable fields and to-one
relationship paths. It replaces the current field and preserves direction
prefixes and the rest of the sort list.

## Hover information

Hover over a recognized DSL declaration, option, type, or helper to see its
signature or type. Where Ash exposes documentation for the item, the tooltip
shows it too. Hover over a resource or declaration name to read its authored
`description`, including descriptions supplied by a module attribute.
Named declarations also show the documentation from the active Ash or
extension schema when they have no authored description. Positional arguments
with their own schema documentation show it on hover. Signal names in `emit`
and `on` show the selected signal’s description, phase, and payload arguments.
Spark warns at an explicit static `values` entry that fails the signal's type
or constraints. A
`pipe_through` reference shows the description of the pipeline Ash uses,
including pipelines supplied by nested Spark and compiled Ash fragments. If an
action in a resource fragment uses different declarations in different resources,
hover shows the description for each resource.
Registered helpers show their declared arguments. Projects that
delegate to a language server can display its hover results when it supports
`textDocument/hover`.

## Autocomplete

Calculation calls inside Ash expressions report unknown or invalid inputs at the
input name. A missing required input is reported on the call. Ash's warning
about using `load` on an expression calculation points to the option.

Sorts such as `prepare build(sort: [rank: {%{weight: 2}, :desc}])`
complete the arguments of the selected calculation. Native sort validation
checks preparations, relationship and aggregate sorts, and pagination's
`stable_sort`. Loads complete calculation arguments and aliases in the
selected resource, including under relationships. Native argument validation
checks preparation loads, calculation dependencies, and PubSub loads without
running calculation load callbacks.

Native aggregate diagnostics point to the failing relationship hop, join
filter path, field, or read action. Explicit read actions must accept empty
input, so a required argument needs a default.

Use **Trigger Suggest** in a Spark file to see the declarations or options
available in the current block, including types in casts such as
`type(points, :integer)` and `:auto` for inferred calculation types.
Typing a comma after an attribute type, as in `attribute :title, :string,`,
suggests option keys. Option values also get suggestions based on their Ash types.
Type suggestions include aliases registered with Ash and enums, new types,
typed structs, and embedded resources from Spark sources and open buffers. The same types are
available inside array declarations such as `(array, Example.Status)`.
Relationship targets and domain registrations suggest resources from Spark
sources and from compiled Ash domains configured for the Mix project. Domain
options include those configured domains and the domains declared or inferred
from Spark resources. Type `__MODULE__.` to complete nested module names
relative to the enclosing declaration. Relationships to compiled resources use Ash metadata
for field and action suggestions. Attached compiled resource fragments also
contribute inherited fields and read actions. Live Spark declarations take
precedence when available. Expressions suggest declared attributes,
calculations, aggregates, relationships, and Ash expression functions such as
`today()` and `contains(...)`. An `upsert_condition` also suggests
`upsert_conflict(...)` and completes its incoming record attribute. After a relationship name
and a dot, suggestions follow the relationship to its destination resource.
In a path-based check such as `comment.exists(...)`, target suggestions start
with the relationships on the receiver. Inline aggregates such as
`count(MyApp.Comment, ...)` suggest relationship
paths and project resources as targets. Their `field:`, `filter:`, and
`query:` options suggest fields or settings for the aggregate target.
Declared aggregates suggest targets, fields, and read actions that can run
without required arguments. A `join_filter` completes the next relationship
on the aggregate's path. Inside relationship and aggregate filters,
`parent(...)` switches suggestions to the parent resource. Join filters follow the parent chain at each join.
Keyword and map filters also suggest field names, including in nested
relationships and inline aggregate `query:` options. Inside a field's predicate list, for example
`[status: [...]]`, completion offers predicates such as `eq` and `in`. A
`filter_input:` option suggests public fields and relationships. An
attribute with `filterable? :simple_equality` suggests equality predicates.
A read action's `get_by` option suggests filterable attributes, calculations,
and aggregates. Ash adds these fields as lookup arguments, so they also appear
in `arg(...)` and code interface argument completion. An invalid lookup field
is underlined at its atom.
For a code interface on a read, update, or destroy action, `get_by`
suggests filterable fields on the target resource. Invalid keys get a
warning on the field name.
Interface `exclude_inputs` and custom input `transform to:` suggest the
inputs of the target action or calculation. For `transform to:`, completion
also suggests later custom inputs that pass the value to the action or
calculation. The editor underlines invalid transform targets, including chains
that leave a value under an unaccepted name, and positional arguments excluded
by the interface. Private action arguments are separate from positional inputs
and transform destinations. Interfaces for actions that accept
`private_arguments` can supply them through that option, including in
`default_options`. Inside that map, completion suggests the selected action's
private arguments and known literal values. Warnings underline public, unknown,
or invalid keys. For built-in types that can be checked at compile time, warnings
underline default values that fail the action argument's type or constraints. When a module
attribute supplies a default map or key, the warning points to the affected
value or attribute reference in the interface.
Interface `default_options` completion follows the selected action. Inside a
module attribute reused by several interfaces, completion offers the options
and values shared by their actions. The editor also
offers keys inside declarative query, pagination, bulk, and stream options
when the action supports them. Invalid defaults get a warning on the option
key. A named zero-arity host implementation can supply dynamic defaults.
Within a default query, completion for sorts, filters, loads, and selected
fields follows the interface's target resource. Invalid references are
underlined even when the interface is declared on a domain.
Type constraint lists suggest the remaining choices from the underlying type.
For example, after `signs: [:positive, :` on a duration attribute, the editor
offers `:negative` and `:zero`. This also works in array item constraints and
union branches. Native constraint errors underline the rejected value in
resource declarations, including scalar constraints such as `min: "ten"`
and invalid list members in the failing union arm. If a module attribute
supplies a constraint list, the editor underlines its reference at the use site.
While editing the constant itself, completion offers keys and values shared
by its constraint uses, including nested constraints and `new_type` uses.
Expression functions suggest keyword options declared in their Ash signatures.
For example, `string_split(title, " ", trim?: true)` offers `trim?` with its
description, then `true` and `false` for the value. Options also complete in an
explicit keyword list. The editor warns on unknown option names and static
values that do not match the option's declared type, including literal lists,
maps, tuples, and references to fields with known types. The editor also checks
declared `arg(...)` values and the return types of helpers whose Ash signatures
determine the result. A positional argument with an incompatible known type
gets a warning on the argument expression. Value completion includes
compatible fields and finite literals. When an earlier operand has a known
result type, completion uses it to select compatible function signatures.
This includes arguments inferred from `get_by` and arguments declared by the
action or calculation. Shared changes and pipeline steps offer suggestions
that work for every applicable caller, even when they use different overloads.
Warnings also use the input types of applicable actions for resource-wide
changes, validations, preparations, and pipeline steps.
Inside `arg(...)` and `arg.name`, it uses the expected option type
to filter arguments declared on the action or calculation, including those
Ash generates from `get_by` fields. `ref(...)` and
`atomic_ref(...)` also use the expected type to filter field suggestions
when you select the final field. The same checks use the signatures of registered Ash custom
expressions and functions from the active data layer. Inside a relationship
`exists(...)` body they follow the related resource, and `parent(...)`
restores the enclosing resource's function schema. Resource targets written
with an alias or a `__MODULE__` prefix use the same schema as fully qualified
module names. Inline aggregate filters and query options use the aggregate
target's schema. Each join filter uses the resource at the end of its own
relationship path. Passing a resource or relationship path into an aggregate
or `exists(...)` with `|>` uses the same scope. Explicit calls such as
`call(:string_split, title, " ", trim?: true)` use the named function's option
schema.

Defaults for attributes and action arguments suggest finite values from the
declared type, including enums, booleans, and constrained atoms. Completion
also works inside array defaults and constants used as defaults.
In `new_type` declarations, invalid literal constraints such as
`min: "ten"` on an integer subtype are underlined at the value, including
when no resource uses the type yet. Range initialization errors also point to
the bound, resolution, or anchor when the range uses a built-in inner type.
Resource attributes and action arguments use the same source locations for
range constraint errors raised by Ash. The editor also follows range constraints
into initialized union arms and fields in maps, keyword lists, structs, and
tuples. For ranges inherited from a `new_type` declared in Spark, the editor
uses Ash’s constraint precedence and points to the authored value. This also
works for host-defined ranges. Ash’s native initialization identifies the
failing union arm or composite field even when another branch contains the
same value.
Lists with schema-defined choices suggest the values that have yet to be
entered. This includes interface `functions`, nested bulk strategies, and
registered behavior arguments.
In a resource or domain code interface, `define` completes action names and
`define_calculation` completes calculation names from the target resource and
its attached fragments. In `args` lists, action interfaces suggest inputs
and custom inputs. The editor completes `get_by_identity` from the resource’s
declared identities and skips identity keys already supplied by the lookup.
Native warnings underline each invalid `args` binding in resource and domain
interfaces, including bindings inside `{:optional, ...}`, `{:arg, ...}`, and
`{:ref, ...}` tuples.
Calculation interfaces also support completion within
`{:arg, :name}`, `{:ref, :name}`, and optional argument tuples.
Sorts suggest sortable fields from the current or related resource and
directions such as `:asc` and `:desc_nils_last`. Inline aggregate query
options suggest fields for selections and follow nested relationship loads.
Calculation loads suggest the selected calculation's declared arguments.
Expression calls
also suggest declared argument keys, including related calculations and a
quoted calculation name passed to `call(...)`.
Inside an action or calculation, `arg(...)` and `arg.` suggest its declared
arguments, including declarations below the cursor. `ref(...)` suggests fields
from the current resource, or from the destination when you supply a
relationship list. In that list, each segment suggests the next relationship.
`atomic_ref(...)` suggests attributes. Action options such as
`accept` and identity keys suggest attributes from the resource and its
fragments. Identity keys also suggest calculations. Native warnings underline
each key that references an unknown field or a field of the wrong kind.
`accept`, `default_accept`, and the input lists in `defaults`
suggest writable attributes. `require_attributes` and `allow_nil_input`
suggest attributes accepted by the action, including via an inherited default.
Compiler feedback points to the individual field in an `accept`,
`default_accept`, `defaults`, `require_attributes`, or `allow_nil_input` list.
`upsert_fields` also completes the attribute lists inside `:replace` and
`:replace_all_except` tuples. Native warnings underline unknown attributes in
`upsert_fields` and `action_select`, and unknown identities in `upsert_identity`.
In `multitenancy`, `attribute` offers attributes declared on the resource and in
its fragments. Native warnings underline an unknown tenant attribute or the
strategy value when the data layer or configuration cannot use it.
Options with a fixed set of values also offer those values, such as `true`,
`false`, and `:by_default` for `countable`.
For `compare(...)` and `numericality(...)`, both the field being checked and
a reference operand such as `{:ref, :field}` use the action's inputs for
completion. A shared pipeline or resource-wide validation suggests the inputs
available to every applicable action. Warnings underline operands that an
action cannot access and name the affected actions. A comparison against a
literal such as `{:value, :published}` requires no field or argument.
Through paths such as `through [:post_tags, :tag]` offer the next
relationships from the resource reached by the preceding hops. Native
relationship feedback points to the missing hop, destination module, join
field, or incompatible field when it appears in the source.

For temporal periods, native errors point to the declared type, the invalid
constraint key, or the period entry in an action's accepted inputs.
For `temporal_keys`, completion offers the period name for each relationship
endpoint or `nil` for a non-temporal resource. Native warnings underline the
mismatched tuple entry or the relationship name when the option is omitted.

In `manage_relationship(...)`, completion offers relationship names and Ash's
native options. The values of `value_is_key:` and `order_is_key:` come from
the destination resource. Native managed relationship warnings point to the
argument, relationship, or option where the change is declared, including in
an attached fragment's pipeline. Cascade changes also suggest their native
options.
In `run reactor(...)`, `compose`, and `recurse`, completion offers Reactor
declarations in Spark and Reactor modules compiled in the project. Native
warnings underline the target when it is invalid or the action is missing a
required Reactor input.
Within `compose` and `recurse`, an `argument` declaration suggests child inputs
that the step has yet to supply. Reactor compiler errors point to the extra
argument or to the step missing inputs.
When sibling steps reuse a child Reactor, Spark points to the first failing
step. A recursion step without a termination condition is underlined at its
name.
Reactor templates complete input names, step results, and enclosing map names.
`wait_for` completes visible step names in single and list forms. A missing
dependency is underlined at its name. When Reactor detects a dependency cycle,
the editor underlines the references that form it.
Steps inside an Ash `transaction` can use inputs and results from the enclosing
workflow. Errors underline unknown input and result names or an invalid
transaction return value. A `group` or `around` step has its own scope. Its nested steps complete
the container's declared arguments and local results. Unknown names there
produce warnings because host callbacks can supply additional inputs or steps.
For a map `return`, completion offers its direct child steps. For a switch
branch `return`, completion includes steps from that branch and its enclosing
scope. Warnings underline an invalid return target or a map that requires a
return declaration.
Errors point to an unknown result or return reference, or an undeclared input in
a top-level step, map, or switch branch. In maps and switch branches, unresolved
result and element names produce warnings because steps can be added at runtime.
Inside `implementation(...)`, the
editor suggests names from the project's `:spark_file_bindings` configuration.
When a declaration's schema specifies a type for the value, suggestions are
limited to compatible implementations. For example, the `using` option in a
code-interface input transform accepts a function of arity one.
For `lazy(implementation(...))` and `fragment(implementation(...), ...)`, the
editor suggests bindings accepted by the expression. A bound fragment capture
with the wrong argument count reports an error at the Spark declaration.
The language server reads Spark DSL schemas from the project’s library, its
registered extensions, and extensions selected by the current declaration or
its fragments. The schema for each section and declaration governs its own
children and options. For example, an Ash resource without AshGraphql reports
an unknown `graphql` section. With AshGraphql configured, a `policy` inside
`graphql` → `queries` is flagged on the `policy` name and omitted from suggestions
there. Ash’s `policies` section still offers `policy` at its proper location.

Selections later in the current buffer are available to completion. It uses the live editor buffer,
so suggestions work while you are typing inside an unfinished block. If
an earlier declaration has a syntax error, completion can resume at the next
file-level declaration at the same indentation.

## Check the grammar

Run **Ash Spark: Check syntax highlighting** in the same workspace. The check
uses the installed editor's TextMate and Oniguruma libraries. It tests the
comment-like, field-policy, typed-literal, embedded-resource, recursive-type, temporal, Reactor,
domain-interface, external-domain, multitenancy, relationship, signal-publication,
and extension fragment fixtures compiled by Ash.
It also checks multiline expressions and recovery to resource declarations after
nested calls. Ash’s schema coverage test checks the grammar’s section, type alias,
and named entity scopes against the bundled DSL schemas. Outside the workspace,
run `node check_highlighting.cjs` from this directory. If your editor is
installed elsewhere, pass its
`resources/app/node_modules` directory as the first argument or set
`SPARK_EDITOR_MODULES` to that path. If the editor packages its modules in an
ASAR archive, run the workspace task to use the editor's own runtime.

Set `SPARK_EDITOR_MODULES` and run the schema test from the Ash checkout to
test the actual editor scopes for generated core DSL samples. The samples
include sections, named entities, inline and block options, and type aliases.
Entity names are checked in bare and parenthesized calls, including nested
declarations and calls with optional arguments omitted.

```sh
SPARK_EDITOR_MODULES="/Applications/Cursor.app/Contents/Resources/app/node_modules" \
  mix test test/spark_file/schema_coverage_test.exs
```

For a standalone VS Code installation that packages its libraries in ASAR,
set `SPARK_EDITOR_EXECUTABLE` to the editor binary to use its bundled runtime.
For example, on macOS:

```sh
SPARK_EDITOR_EXECUTABLE="/Applications/Visual Studio Code.app/Contents/MacOS/Code" \
  mix test test/spark_file/schema_coverage_test.exs
```

## Check an installed VSIX

Run the editor smoke test from the Ash checkout with Node.js 22 or later and a
working Mix toolchain on `PATH`. It installs the supplied VSIX into a temporary
profile, opens a Spark resource, and checks completion, source-located errors and
warnings after an unsaved edit, and block insertion.

The default mode also checks the rendered colors of matching `do` and `end`
tokens through the editor's local debugger. Use `--tokenizer` for release builds
that disable the renderer debugger, such as Cursor. This mode runs the installed
grammar through the editor's bundled TextMate engine after the extension-host
checks.

```sh
vsix=$(python3 tools/spark-vscode/package_vsix.py)
app="/Applications/Visual Studio Code.app"
node tools/spark-vscode/check_editor.cjs \
  "$app/Contents/MacOS/Code" "$app/Contents/Resources/app/bin/code" "$vsix"

app=/Applications/Cursor.app
node tools/spark-vscode/check_editor.cjs \
  "$app/Contents/MacOS/Cursor" "$app/Contents/Resources/app/bin/cursor" "$vsix" --tokenizer
```
