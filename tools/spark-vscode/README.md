# Ash Spark syntax highlighting

This local, declarative extension highlights `.spark` files and supplies comment
toggling, bracket matching, auto-closing pairs, and indentation for `do … end` blocks. It contains no executable
extension code.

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
`SPARK_EDITOR_MODULES` to that path.

Set `SPARK_EDITOR_MODULES` and run the schema test from the Ash checkout to
test the actual editor scopes for generated core DSL samples. The samples
include sections, named entities, inline and block options, and type aliases.
Nested declarations appear inside their parent sections or entities.
Entities are checked with all positional arguments and with optional arguments
omitted, so both declaration forms exercise the editor grammar.

```sh
SPARK_EDITOR_MODULES="/Applications/Cursor.app/Contents/Resources/app/node_modules" \
  mix test test/spark_file/schema_coverage_test.exs
```
