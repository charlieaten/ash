# Ash Spark syntax highlighting

This local, declarative extension highlights `.spark` files and supplies comment
toggling, bracket matching, and auto-closing pairs. It contains no executable
extension code.

Open `ash-spark.code-workspace` in VS Code or Cursor to run the workspace task
**Ash Spark: Package and install syntax highlighting** and select your editor.
Use **Ash Spark: Package syntax highlighting** to generate the local VSIX alone.
The same build works from a terminal in this directory.

```sh
python3 package_vsix.py
```

Use **Extensions: Install from VSIX…** in VS Code or Cursor and choose the
generated file. You can also install it from a terminal:

```sh
code --install-extension ash-spark-0.1.0.vsix
cursor --install-extension ash-spark-0.1.0.vsix
```

Open the Ash repository's `test/spark_file/fixtures/comment_like.spark` to see
resources, actions, relationship names, and multiline policy expressions.

## Check the grammar

Run **Ash Spark: Check syntax highlighting** in the same workspace. The check
uses the installed editor's TextMate and Oniguruma libraries. It tests the
comment-like, field-policy, typed-literal, embedded-resource, temporal, Reactor,
domain-interface, external-domain, multitenancy, relationship, signal-publication,
and extension fragment fixtures compiled by Ash.
It also checks multiline expressions and recovery to resource declarations after
nested calls. Ash’s schema coverage test checks the grammar’s section, type alias,
and named entity scopes against the bundled DSL schemas. Outside the workspace,
run `node check_highlighting.cjs` from this directory. If your editor is
installed elsewhere, pass its
`resources/app/node_modules` directory as the first argument or set
`SPARK_EDITOR_MODULES` to that path.
