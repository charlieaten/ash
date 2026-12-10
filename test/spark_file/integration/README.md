# Spark parity checks

The schema audit reads the DSL extensions in the compiled Ash application.
It checks that each section, entity, entity argument, and option can lower
through the Spark generator. It also checks the core expression function
registry and the checked-in editor grammars. The runtime comparisons compile
representative resources through the normal Ash pipeline and exercise their
declarations over actual records.

| Behavior | Evidence |
| --- | --- |
| Core DSL syntax and active schema inventory | [Schema coverage](../schema_coverage_test.exs) |
| Policies, actions, calculations, identities, and resource metadata | [Native resource comparisons](../native_parity_test.exs) |
| Relationships, read actions, and aggregates | [Relationship tests](../relationships_test.exs) and the PostgreSQL integration below |
| Signal authorization and rollback | [Native signal comparisons](../signal_parity_test.exs) and the Tastebuds Comment Like integration below |
| Named helpers, schema validation, extension activation, and host bindings | [Behavior tests](../behaviors_test.exs) and the packaged extension integration below |
| Expressions, portable literals, and references to host code | [Operator comparisons](../operator_parity_test.exs) and [expression tests](../expression_test.exs) |
| Editor completion, hover, errors, and warnings after an unsaved edit | [Packaged LSP checks](check_state_machine_lsp.cjs), [Cursor and VS Code smoke tests](../../../tools/spark-vscode/README.md#check-an-installed-vsix), and [Grok Build verification](../../../tools/spark-grok/README.md#verify-the-local-build) |

Run `mix test` from the Ash checkout for the full suite. The database and
extension integrations below use compiled application dependencies and run
separately. The editor checks use isolated editor profiles or the local
Grok terminal harness.

## Tastebuds Comment Like parity on PostgreSQL

Run this check from an Ash checkout with Mix dependencies installed, PostgreSQL
16 or later on `PATH` through `pg_config`, and a Tastebuds checkout with its test
dependencies compiled. The script loads AshPostgres and its dependencies from
the Tastebuds build directory, registers its data layer with Spark, and uses Ash
from the current checkout. Set
`TASTEBUDS_BUILD_PATH` if the Tastebuds build lives outside `_build/test`.

```sh
sh test/spark_file/integration/check_tastebuds_comment_like.sh /path/to/tastebuds
```

The script starts PostgreSQL on a private temporary Unix socket and cleans up
when it exits. It reads the native Comment Like resource from Tastebuds and
redirects it to the test domain, repo, and table. Both resource versions use the
same simplified related resources and signal contract.

The assertions cover PostgreSQL table and reference metadata, composite primary
keys, create and read policies, relationship loading, duplicate likes, destroy
policies after membership changes, foreign-key cascades, and the values sent in
the `comment_liked` signal. The regular Ash test suite also exercises the Spark
fixture over Mnesia. The PostgreSQL check also verifies relationship names and
delete options in Spark completion using the installed AshPostgres schema.

The same check also runs custom aggregates on PostgreSQL. An application-defined
helper supplies the implementation in a resource aggregate, an inline Ash
expression, and a query-local aggregate added by `prepare build(...)`. Each
form is compared with its native Ash equivalent over the same rows, including
an empty relationship.

The through relationship fixture also checks nested `parent(...)` filters.
With an AshPostgres build that supports `:through_relationship_ancestor_filters`,
the check verifies that the PostgreSQL join uses the right ancestor, even when
multiple paths lead to the same row. The test also exercises actor templates
inside those filters. Older builds exercise the explicit unsupported error.

## Bounded relationship filters and aggregates across data layers

Pass AshSql and AshPostgres source checkouts to compile the current Ash and both
adapters together in a temporary Mix project. This uses the Tastebuds lockfile
and recompiles its locked dependencies from source. With a prefetched Tastebuds
checkout, set `TASTEBUDS_DEPS_PATH` to its dependency directory if it lives outside
`deps`. Without prefetched sources, Mix fetches the dependencies for the temporary
project. This invocation requires the adapter to exercise both ancestor-scoped
SQL filters and bounded aggregates across PostgreSQL and Mnesia. The isolated
project uses Ash’s default policy for statically forbidden reads and verifies
that a bounded input filter matches no rows when its related policy denies access.

The following revisions were verified together. The companion adapter revisions
are on the local `codex/spark-through-aggregate` (AshSql) and
`codex/spark-through-ancestor` (AshPostgres) branches.

| Repository | Revision |
| --- | --- |
| Ash | This `codex/spark-file-prototype` checkout |
| AshSql | `b770b19160d7d282140fe4375d4aa03a6ddb5d76` |
| AshPostgres | `0562a80ea2d4dd2c4ee631d2426948e2b6b7ceea` |
| Tastebuds | `5c82ac601ee2b94b9836a242e18b0712dabac14b` |

Run from the Ash checkout containing this script.

```sh
sh test/spark_file/integration/check_tastebuds_comment_like.sh \
  /path/to/tastebuds /path/to/ash_sql /path/to/ash_postgres
```

The cross-layer fixture verifies count, sum, first, list, exists, and a custom
aggregate. It also checks nested join filters, strict authorization, and using
aggregate results in PostgreSQL filters and sorts. Both PostgreSQL-only and
cross-layer checks distinguish the immediate parent in a terminal join filter
from the aggregate source in its query filter.

## AshStateMachine runtime and packaged language server

Run this check with the Ash test dependencies installed, Node.js and `unzip`
on `PATH`, and a compatible AshStateMachine dependency compiled in a local
application. Give it the extension's `ebin` directory and the VSIX to verify.

```sh
sh test/spark_file/integration/check_state_machine.sh \
  /path/to/app/_build/test/lib/ash_state_machine/ebin \
  /path/to/ash-spark.vsix
```

The check compares equivalent native and Spark resources against the real
extension. It checks both state changes, rejection of an invalid transition,
and a read that uses an Ash expression. It then opens the Spark fixture over
the VSIX's language server protocol transport, verifies completion for helpers
from the attached fragment and for the read expression, and checks that the
server reports the unknown state and primary read warning on the originating
tokens. Removing the fragment in the open buffer verifies that its helper
names disappear from completion.


## Registered AshGraphql and AshPostgres

Pass the application's compiled dependency directory as the optional third
argument to `check_state_machine.sh`. The fixture registers the real
AshGraphql providers at project level, compiles resource and domain fragments,
and queries the generated Absinthe schema. The packaged language-server check
also exercises completion, hover, and source ranges inside the registered DSL.
It selects the PostgreSQL provider from the same registry and checks that
switching a resource to ETS removes PostgreSQL-only expression functions.

When the compiled dependency directory also contains `Ash.Algolia`, the same
command registers it as a resource extension through
`config :ash, :spark_file_extensions, resource: [Ash.Algolia]`.
The [Algolia fixture](algolia.spark) compares index settings and the output of
host-bound projection callbacks with an equivalent native resource. The
packaged language server completes and documents installed index settings,
suggests registered projection callbacks, and underlines a misspelled setting.
The check builds objects locally and requires no Algolia credentials.

```sh
sh test/spark_file/integration/check_state_machine.sh \
  /path/to/app/_build/test/lib/ash_state_machine/ebin \
  /path/to/ash-spark.vsix \
  /path/to/app/_build/test/lib
```
