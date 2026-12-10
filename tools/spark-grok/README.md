# Spark highlighting in Grok Build

The Ash checkout provides a Syntect grammar for `.spark` and `ash-spark`
fences. Grok Build compiles its syntax definitions into the binary, so use
a Grok source build with the syntax patch in this directory to enable highlighting.
The released binary can use the checkout's language server through
`.grok/lsp.json` when Grok's LSP tools are enabled.

The patches target the public Grok Build commit `2bdd1d6`, which records
`559751fdcec02d413e4c57c8832ab275e4f44980` in `SOURCE_REV`.
[Source snapshot](https://github.com/xai-org/grok-build/commit/2bdd1d6)

Set `ash_checkout` and `grok_checkout` to the absolute paths of those
checkouts, then run:

```sh
git -C "$grok_checkout" apply --check "$ash_checkout/tools/spark-grok/grok-build-syntax.patch"
git -C "$grok_checkout" apply "$ash_checkout/tools/spark-grok/grok-build-syntax.patch"
git -C "$grok_checkout" apply --check "$ash_checkout/tools/spark-grok/grok-build-lsp-startup.patch"
git -C "$grok_checkout" apply "$ash_checkout/tools/spark-grok/grok-build-lsp-startup.patch"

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

## Use compiler feedback

Start the built CLI from the trusted Ash checkout with Node.js and Mix on
`PATH`. Enable Grok's LSP tools for the session.

```sh
GROK_LSP_TOOLS=1 "$grok_checkout/target/debug/xai-grok-pager"
```

The LSP startup patch preserves edits made while Grok initializes the
server. Compiler errors and warnings include line numbers in Grok's tool
results. If Mix is still compiling, feedback can arrive with the next
tool result.

## Verify the local build

From the Ash checkout, run the built CLI with `inspect --json` and check that
`lspServers` lists `ash-spark` for `.spark`, with its source set to the checkout's
`.grok/lsp.json`.

Copy the terminal test to the Grok checkout and run it against the built binary.
The test uses Grok's own terminal harness and a local mock model. It verifies
syntax colors in a `.spark` edit diff and in both supported Markdown fences.

```sh
cp "$ash_checkout/tools/spark-grok/spark_highlighting.rs" \
  "$grok_checkout/crates/codegen/xai-grok-pager-pty-harness/tests/spark_highlighting.rs"

cd "$grok_checkout"
PAGER_BINARY="$grok_checkout/target/debug/xai-grok-pager" \
  cargo test --locked -p xai-grok-pager-pty-harness --test spark_highlighting \
  highlights_spark_file_diffs_and_markdown_fences -- --nocapture
```

With Mix dependencies available in the Ash checkout, run the diagnostic test
to verify hover and the compiler's line-numbered warning and error after the
first edit in a fresh session. The fixture enables LSP in its isolated Grok profile.

```sh
ASH_SPARK_CHECKOUT="$ash_checkout" \
PAGER_BINARY="$grok_checkout/target/debug/xai-grok-pager" \
  cargo test --locked -p xai-grok-pager-pty-harness --test spark_highlighting \
  reports_spark_diagnostics_after_edit -- --ignored --nocapture
```
