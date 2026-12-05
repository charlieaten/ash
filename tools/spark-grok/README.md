# Spark highlighting in Grok Build

The Ash checkout provides a Syntect grammar for `.spark` and `ash-spark`
fences. Grok Build compiles its syntax definitions into the binary, so use
a Grok source build with the patch in this directory to enable highlighting.
The released binary can use the checkout's language server through
`.grok/lsp.json`.

The patch targets [Grok Build's open source checkout](https://github.com/xai-org/grok-build).
It was checked against the snapshot whose `SOURCE_REV` is
`559751fdcec02d413e4c57c8832ab275e4f44980`.

Set `ash_checkout` and `grok_checkout` to the absolute paths of those
checkouts, then run:

```sh
git -C "$grok_checkout" apply --check "$ash_checkout/tools/spark-grok/grok-build-syntax.patch"
git -C "$grok_checkout" apply "$ash_checkout/tools/spark-grok/grok-build-syntax.patch"

cd "$grok_checkout"
export GROK_EXTRA_SYNTAX_DIR="$ash_checkout/.grok/syntaxes"
cargo build --locked -p xai-grok-pager-bin
```

Launch the built CLI from the Ash checkout. Its file reads and edits use
the grammar for `.spark` paths, and markdown fences can use `spark` or
`ash-spark`. Rebuild after changing the grammar. The Grok grammar covers
declarations, block keywords, comments, strings, sigils, options, symbols,
types, and literals. The TextMate grammar in `tools/spark-vscode` provides
the more detailed VS Code and Cursor scopes.
