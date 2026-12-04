const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const candidates = [
  process.argv[2],
  process.env.SPARK_EDITOR_MODULES,
  "/Applications/Cursor.app/Contents/Resources/app/node_modules",
  "/Applications/Visual Studio Code.app/Contents/Resources/app/node_modules",
  "/usr/share/cursor/resources/app/node_modules",
  "/usr/share/code/resources/app/node_modules",
].filter(Boolean);
const modules = candidates.map(directory => path.resolve(directory)).find(directory =>
  fs.existsSync(path.join(directory, "vscode-textmate")) &&
  fs.existsSync(path.join(directory, "vscode-oniguruma", "release", "onig.wasm"))
);

async function main() {
  if (!modules) throw new Error("Pass the editor's resources/app/node_modules directory or set SPARK_EDITOR_MODULES.");

  const { Registry } = require(path.join(modules, "vscode-textmate"));
  const onig = require(path.join(modules, "vscode-oniguruma"));
  const wasm = fs.readFileSync(path.join(modules, "vscode-oniguruma", "release", "onig.wasm"));
  await onig.loadWASM(wasm.buffer.slice(wasm.byteOffset, wasm.byteOffset + wasm.byteLength));

  const registry = new Registry({
    onigLib: Promise.resolve({
      createOnigScanner: patterns => new onig.OnigScanner(patterns),
      createOnigString: source => new onig.OnigString(source),
    }),
    loadGrammar: async () => JSON.parse(fs.readFileSync(
      path.join(__dirname, "syntaxes", "ash-spark.tmLanguage.json"), "utf8"
    )),
  });

  const grammar = await registry.loadGrammar("source.ash-spark");
  const fixture = fs.readFileSync(
    path.join(__dirname, "..", "..", "test", "spark_file", "fixtures", "comment_like.spark"), "utf8"
  );

  function expect(source, text, scope) {
    const expected = scope + ".ash-spark";
    const matches = source.split("\n").some(line =>
      grammar.tokenizeLine(line).tokens.some(token =>
        line.slice(token.startIndex, token.endIndex) === text &&
        token.scopes.at(-1) === expected
      )
    );

    assert(matches, `Expected ${JSON.stringify(text)} to have scope ${expected} in ${JSON.stringify(source)}`);
  }

  expect(fixture, "SparkExamples.Reviews.CommentLike", "entity.name.type");
  expect(fixture, "user", "variable.other.property");
  expect(fixture, "create", "entity.name.function");
  expect(fixture, ":active", "constant.other.symbol");
  expect(fixture, "actor", "variable.language");
  expect("    ranking { threshold 10 }", "ranking", "entity.name.section");
  expect("    use_options { extensions [MyApp.Search] }", "use_options", "keyword.control.section");
  expect("    domain MyApp.Blog external", "external", "keyword.control");
  expect("    id uuid primary_key", "id", "variable.other.property");
  expect("attribute amount, decimal, default:decimal(\"10.10\")", "decimal", "support.function.type");
  expect("attribute due, date, allow_nil?:false", "false", "constant.language");
  expect("attribute tags, :array", ":array", "constant.other.symbol");
  expect("defaults [read, create: :*]", ":*", "constant.other.symbol");
  expect('expr(extra[:"external-id"])', "external-id", "constant.other.symbol");
  expect("expr(2.5e-4 * rate)", "2.5e-4", "constant.numeric");
  const description = String.raw`description "\"quoted\" # inside" # comment`;
  expect(description, "# comment", "comment.line.number-sign");
  expect(description, String.raw`\"`, "constant.character.escape");

  console.log("Spark syntax highlighting passed (17 scope checks).");
}

main().catch(error => {
  console.error(error.message);
  process.exitCode = 1;
});
