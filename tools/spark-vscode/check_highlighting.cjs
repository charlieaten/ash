const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const {blockEnd} = require("./block-edit.cjs");

const schemaMode = process.argv[2] === "--schema";
const schemaFile = schemaMode ? process.argv[3] : undefined;
const candidates = [
  schemaMode ? undefined : process.argv[2],
  process.env.SPARK_EDITOR_MODULES,
  process.resourcesPath && path.join(process.resourcesPath, "app", "node_modules"),
  process.resourcesPath && path.join(process.resourcesPath, "app", "node_modules.asar"),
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
  if (schemaMode && !schemaFile) throw new Error("--schema requires a probe file.");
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

  const manifest = JSON.parse(fs.readFileSync(path.join(__dirname, "package.json"), "utf8"));
  const language = JSON.parse(fs.readFileSync(path.join(__dirname, "language-configuration.json"), "utf8"));
  const grammarConfig = manifest.contributes.grammars[0];
  const grammar = await registry.loadGrammarWithConfiguration(grammarConfig.scopeName, 1, {
    balancedBracketSelectors: grammarConfig.balancedBracketScopes,
  });
  const fixtures = path.join(__dirname, "..", "..", "test", "spark_file", "fixtures");
  const graphql = fs.readFileSync(path.join(fixtures, "graphql_posts.spark"), "utf8");
  const commentLike = fs.readFileSync(path.join(fixtures, "comment_like.spark"), "utf8");
  const literals = fs.readFileSync(path.join(fixtures, "typed_literals.spark"), "utf8");
  const recursiveTypes = fs.readFileSync(path.join(fixtures, "recursive_types.spark"), "utf8");
  const namedTypes = fs.readFileSync(path.join(fixtures, "named_types.spark"), "utf8");
  const simpleStorage = fs.readFileSync(path.join(fixtures, "simple_storage.spark"), "utf8");
  const patchedAttributes = fs.readFileSync(path.join(fixtures, "patched_attributes.spark"), "utf8");
  const embeddedTypes = fs.readFileSync(path.join(fixtures, "embedded_types.spark"), "utf8");

  const temporal = fs.readFileSync(path.join(fixtures, "temporal.spark"), "utf8");

  const publications = fs.readFileSync(path.join(fixtures, "signal_publications.spark"), "utf8");

  const reactor = fs.readFileSync(path.join(fixtures, "reactor_composition.spark"), "utf8");

  const policyFields = fs.readFileSync(path.join(fixtures, "policy_fields.spark"), "utf8");

  const interfaces = fs.readFileSync(path.join(fixtures, "domain_interfaces.spark"), "utf8");

  const tenants = fs.readFileSync(path.join(fixtures, "multitenancy.spark"), "utf8");

  const externalDomain = fs.readFileSync(path.join(fixtures, "external_domain.spark"), "utf8");

  const tags = fs.readFileSync(path.join(fixtures, "ordered_tags.spark"), "utf8");

  const extensionFragments = fs.readFileSync(path.join(fixtures, "extension_fragments.spark"), "utf8");

  const inheritedExtensions = fs.readFileSync(path.join(fixtures, "inherited_extensions.spark"), "utf8");

  let checks = 0;

  function tokenize(source) {
    let ruleStack;
    const tokens = source.split(/\r\n|\n|\r/).flatMap((line, lineIndex) => {
      const result = grammar.tokenizeLine(line, ruleStack);
      ruleStack = result.ruleStack;
      return result.tokens.map(token => ({
        text: line.slice(token.startIndex, token.endIndex),
        line: lineIndex,
        scopes: token.scopes,
      }));
    });
    return {tokens, ruleStack};
  }

  function expect(source, text, scope, context) {
    const expected = scope.endsWith(".elixir") ? scope : scope + ".ash-spark";
    const matches = tokenize(source).tokens.some(token =>
      token.text === text &&
      token.scopes.at(-1) === expected &&
      (!context || token.scopes.includes(context + ".ash-spark"))
    );

    assert(matches, `Expected ${JSON.stringify(text)} to have scope ${expected} in ${JSON.stringify(source)}`);
    checks++;
  }

  expect(graphql, "SparkExamples.GraphQL.BlogQueries", "entity.name.type");
  expect(graphql, "SparkExamples.GraphQL.PostMutations", "support.type", "meta.list");
  expect(graphql, "resource", "storage.type.fragment");
  expect(graphql, "dsl", "keyword.control.section", "meta.block");
  expect(graphql, "type", "variable.parameter.option", "meta.block");
  expect(graphql, "queries", "keyword.control.section", "meta.block");
  expect(graphql, "mutations", "keyword.control.section", "meta.block");
  expect(graphql, "post_by_id", "entity.name.function", "meta.block");
  expect(graphql, "publish_post", "entity.name.function", "meta.block");

  expect(commentLike, "SparkExamples.Reviews.CommentLike", "entity.name.type");
  expect(commentLike, "do", "keyword.control.elixir", "keyword.control.block.begin");
  expect(commentLike, "end", "keyword.control.elixir", "keyword.control.block.end");
  assert(language.brackets.some(([open, close]) => open === "do" && close === "end"));
  checks++;

  registry.setTheme({settings: [
    {settings: {foreground: "#101010", background: "#EEEEEE"}},
    {scope: "keyword.control", settings: {foreground: "#2468AC"}},
    {scope: "keyword.control.elixir", settings: {foreground: "#BD713C"}},
  ]});
  // The packed TextMate token metadata uses bit 10 for bracket matching and
  // bits 15 through 23 for the theme foreground index.
  function tokenMetadata(source, offset) {
    const {tokens} = grammar.tokenizeLine2(source);
    let index = 0;
    while (index + 2 < tokens.length && tokens[index + 2] <= offset) index += 2;
    return tokens[index + 1];
  }

  const bracketSample = 'resource Demo do resource do description "end" end end';
  for (const offset of [bracketSample.indexOf(" do") + 1, bracketSample.lastIndexOf("end")]) {
    const metadata = tokenMetadata(bracketSample, offset);
    assert(metadata & (1 << 10), "Expected an actual block delimiter to participate in bracket matching");
    assert.equal(registry.getColorMap()[(metadata >>> 15) & 0x1ff], "#BD713C");
    checks += 2;
  }
  const wrappedBlocks = `resource App.Post # start the body below
do
  attributes
  # start the section below
  do
    title string
  end
  calculations do
    calculate label, string, expr(if(title == "end")
    do
      "do"
    else # alternate label
      title
    end)
  end
end
resource App.Next do end`;
  const delimiters = tokenize(wrappedBlocks).tokens.filter(({text, scopes}) =>
    ["do", "end"].includes(text) && !scopes.some(scope => scope.startsWith("string."))
  );
  assert.equal(delimiters.length, 10);
  checks++;
  for (const token of delimiters) {
    assert.equal(token.scopes.at(-1), "keyword.control.elixir");
    const delimiter = token.text === "do" ? "begin" : "end";
    assert(token.scopes.includes("keyword.control.block." + delimiter + ".ash-spark"));
    checks += 2;
  }
  expect(wrappedBlocks, "title", "variable.other.property", "meta.block");
  expect(wrappedBlocks, "App.Next", "entity.name.type");
  assert.equal(tokenize(wrappedBlocks).ruleStack.depth, 1);
  checks++;

  const increaseIndent = new RegExp(language.indentationRules.increaseIndentPattern);
  const decreaseIndent = new RegExp(language.indentationRules.decreaseIndentPattern);
  for (const line of ["  do", "  do # open below", "  calculate score, integer do"]) {
    assert(increaseIndent.test(line), `Expected indent after ${line}`);
    checks++;
  }
  for (const line of ["  end", "  end)", "  end),", "  end]", "  end}", "  end # close"]) {
    assert(decreaseIndent.test(line), `Expected outdent on ${line}`);
    checks++;
  }
  for (const line of ["  else", "  else # alternate branch"]) {
    assert(decreaseIndent.test(line), `Expected outdent on ${line}`);
    assert(increaseIndent.test(line), `Expected indent after ${line}`);
    checks += 2;
  }
  for (const line of ['  :end', '  end: true', '  ending', '  :do', '  # do', '  description "do"']) {
    assert(!increaseIndent.test(line), `Unexpected indent after ${line}`);
    assert(!decreaseIndent.test(line), `Unexpected outdent on ${line}`);
    checks += 2;
  }

  const template = 'calculate label, string, expr(f"Points: #{points + %{extra: 2}[:extra]}")';
  expect(template, 'Points: ', 'string.quoted.double.template');
  expect(template, '#{', 'punctuation.section.interpolation.begin');
  expect(template, 'points', 'variable.other.property', 'meta.embedded.expression');
  expect(template, '%{', 'punctuation.section.map.begin', 'meta.interpolation');
  expect(template, '}', 'punctuation.section.interpolation.end');
  expect('calculate label, string, expr(f"\\#{points} #{count}")', '\\#', 'constant.character.escape');
  expect('description "Literal #{points}"', 'Literal #{points}', 'string.quoted.double');
  const nativeTemplate = 'expr("Enabled: #{enabled?}; #{if(enabled?, do: "yes", else: "no")}")';
  expect(nativeTemplate, 'Enabled: ', 'string.quoted.double', 'meta.expression');
  expect(nativeTemplate, 'enabled?', 'variable.other.property', 'meta.embedded.expression');
  expect(nativeTemplate, '#{', 'punctuation.section.interpolation.begin');
  expect(nativeTemplate, 'yes', 'string.quoted.double', 'meta.interpolation');

  const enterBinding = manifest.contributes.keybindings.find(({command}) =>
    command === "ashSpark.insertBlockEnd"
  );
  assert(enterBinding.when.split(" && ").includes("ashSpark.canCloseBlock"));
  checks++;

  const blockCases = [
    ["resource App.Post do|", "resource App.Post do\n    |\nend"],
    ["resource App.Post do\n    attributes do|\nend", "resource App.Post do\n    attributes do\n        |\n    end\nend"],
    ["resource App.Post do|\nend", undefined],
    ["  attributes do|\n    attribute title, string\nend", undefined],
    ["    # do|", undefined],
    ['    default: """\n    do|\n    """', undefined],
    ['    default: """\n    do|', undefined],
    ['    default: "do|', undefined],
    ["    switch(:do|)", undefined],
    ["    cond do|)", "    cond do\n        |\n    end)"],
    ["    do # a note|", "    do # a note\n        |\n    end"],
    ['    actions do|\ncalculate label, string, expr(f"#{if(true, do: "end")}")', '    actions do\n        |\n    end\ncalculate label, string, expr(f"#{if(true, do: "end")}")'],
    ['    calculate label, string, expr(f"#{if(true) do|\n    end}")', undefined],
    ['    actions do|\ncalculate value, term, expr(~r/ end /)',
      '    actions do\n        |\n    end\ncalculate value, term, expr(~r/ end /)'],
    ['    actions do|\ncalculate value, string, expr(f"#{if(is_nil(~r/[#}]/), do: "end", else: "do")}")',
      '    actions do\n        |\n    end\ncalculate value, string, expr(f"#{if(is_nil(~r/[#}]/), do: "end", else: "do")}")'],
    ["    actions do|\ncalculate values, term, expr(~w[ end ])",
      "    actions do\n        |\n    end\ncalculate values, term, expr(~w[ end ])"],
    ['attributes do|\ncalculate f, string, expr(f"#{?} + ?#}")',
      'attributes do\n    |\nend\ncalculate f, string, expr(f"#{?} + ?#}")'],
    ["    else|", undefined],
    ["attributes do|\nattribute :名前end, :string", "attributes do\n    |\nend\nattribute :名前end, :string"]
  ];
  for (const [sample, expected] of blockCases) {
    const offset = sample.indexOf("|");
    const source = sample.replace("|", "");
    const insertion = blockEnd(source, offset, "    ", "\n");
    const result = insertion &&
      source.slice(0, offset) + insertion.text.slice(0, insertion.cursor - offset) + "|" +
        insertion.text.slice(insertion.cursor - offset) + source.slice(offset);
    assert.equal(result, expected, sample);
    checks++;
  }
  assert.deepEqual(blockEnd("\tdo", 3, "\t", "\r\n"), {text: "\r\n\t\t\r\n\tend", cursor: 7});
  checks++;

  expect("belongs_to :note, __MODULE__.Note", "__MODULE__", "variable.language", "meta.module.path");
  expect("belongs_to :note, __MODULE__.Note", "Note", "support.type", "meta.module.path");
  expect("belongs_to :note, __MODULE__.\n    Note", "Note", "support.type", "meta.module.path");
  expect("filter Ash.Expr.expr(points > 10)", "Ash.Expr.expr", "support.function", "meta.call");
  expect("attribute :letters, :term, default: 'café # end'", "café # end", "string.quoted.single");
  expect("expr(length('É#}'))", "É#}", "string.quoted.single", "meta.expression");
  expect("default '''\n  words do end\n  '''", "  words do end", "string.quoted.single.heredoc");
  expect("expr(state == :'ready-for-review')", "ready-for-review", "constant.other.symbol", "meta.expression");
  expect("default ['review-state': true]", "review-state", "variable.parameter.option", "meta.list");
  expect(String.raw`expr(state == :'it\'s ready')`, String.raw`\'`, "constant.character.escape", "constant.other.symbol");
  expect("new_type(Example.Label, [subtype_of: :string])", "Example.Label", "entity.name.type");
  expect("use_options([domain: nil])", "domain", "variable.parameter.option", "meta.list");
  const explicitGroup = "attributes([do: (uuid_primary_key :id; attribute :name, :string)])";
  expect(explicitGroup, ":id", "variable.other.property", "meta.block.inline");
  expect(explicitGroup, ":name", "variable.other.property", "meta.block.inline");
  const groupedBlock = "attributes(do: (uuid_primary_key :id; attribute :title, :string))";
  expect(groupedBlock, ":id", "variable.other.property", "meta.block.inline");
  expect(groupedBlock, ":title", "variable.other.property", "meta.block.inline");
  expect("filter expr points > 5", "points", "variable.other.property", "meta.expression");
  expect("calculate :display, auto, expr(type(points, :string))", "auto", "storage.type");
  expect("filter Ash.Expr.expr do: points > 5", "points", "variable.other.property", "meta.expression");
  expect("filter E.expr do\n    points == ^E.arg(:target)\nend", "E.expr", "support.function", "meta.call");
  expect("filter E.expr do\n    points == ^E.arg(:target)\nend", "points", "variable.other.property", "meta.expression");
  expect("filter E.expr do\n    points == ^E.arg(:target)\nend", "arg", "support.function.expression", "meta.expression");
  expect("filter E.expr points > 5", "points", "variable.other.property", "meta.expression");
  expect("calculate(:label, :integer, expr points + 1)", "points", "variable.other.property", "meta.expression");
  expect("filter Ash.Expr.expr(points > 10)", "points", "variable.other.property", "meta.expression");
  expect("filter Ash.Expr.expr do\n    enabled?\nend", "enabled?", "variable.other.property", "meta.expression");
  expect("filter Ash.Expr.where(points >= ^Ash.Expr.arg(:minimum), true)", "Ash.Expr.where", "support.function.expression", "meta.call");
  expect("filter Ash.Expr.where(points >= ^Ash.Expr.arg(:minimum), true)", "arg", "support.function.expression", "meta.expression");
  expect("prepare build(sort: [{Ash.Expr.calc(points, type: :integer), :desc}])",
    "Ash.Expr.calc", "support.function.expression", "meta.call");
  expect("prepare build(sort: [{Ash.Sort.expr_sort(parent.points, :integer), :desc}])",
    "Ash.Sort.expr_sort", "support.function.expression", "meta.call");
  expect("prepare build(sort: [{Ash.Sort.expr_sort(parent.points, :integer), :desc}])",
    "points", "variable.other.property", "meta.expression");
  expect("default -3..5//2", "..", "keyword.operator");
  expect("default -3..5//2", "//", "keyword.operator");
  expect("expr(rank in ^(1..9//2))", "..", "keyword.operator", "meta.expression");
  expect("expr(rank in ^(1..9//2))", "2", "constant.numeric", "meta.expression");
  expect("expr(^__MODULE__.Note)", "Note", "support.type", "meta.module.path");
  expect('expr(%__MODULE__.Note{title: "Draft"})', "__MODULE__.Note", "support.type", "meta.struct");

  const heredoc = [
    'resource do',
    '  description """',
    String.raw`    Value: \x41 and """ inside the string.`,
    '    do',
    '    """',
    'end',
  ].join("\n");
  expect(heredoc, String.raw`\x41`, "constant.character.escape", "string.quoted.double.heredoc");
  expect(heredoc, ' and """ inside the string.', "string.quoted.double.heredoc");
  expect(heredoc, "    do", "string.quoted.double.heredoc");
  expect(heredoc, "end", "keyword.control.elixir", "keyword.control.block.end");

  const interpolatedHeredoc = [
    'expr("""',
    '  Title: #{title}',
    '  Nested: #{string_trim("""',
    '    #{status}',
    '    """)}',
    String.raw`  Literal \#{text}`,
    '  """)',
  ].join("\n");
  expect(interpolatedHeredoc, "  Title: ", "string.quoted.double.heredoc", "meta.expression");
  expect(interpolatedHeredoc, "#{", "punctuation.section.interpolation.begin");
  expect(interpolatedHeredoc, "title", "variable.other.property", "meta.interpolation");
  expect(interpolatedHeredoc, "status", "variable.other.property", "meta.interpolation");
  expect(interpolatedHeredoc, "\\#", "constant.character.escape", "string.quoted.double.heredoc");

  const insideHeredoc = heredoc.indexOf("    do") + "    do".length;
  assert.equal(blockEnd(heredoc, insideHeredoc, "    ", "\n"), undefined);
  assert.equal(blockEnd(heredoc.slice(0, insideHeredoc), insideHeredoc, "    ", "\n"), undefined);
  const afterHeredoc = heredoc + "\nattributes do";
  assert.equal(blockEnd(afterHeredoc, afterHeredoc.length, "    ", "\n")?.text, "\n    \nend");
  checks += 3;

  const afterInterpolated = interpolatedHeredoc + "\nattributes do";
  assert.equal(blockEnd(afterInterpolated, afterInterpolated.length, "    ", "\n")?.text,
    "\n    \nend");
  const nestedHeredocText = 'expr("""\n  #{string_trim("""\n    inner\n    """)} do';
  assert.equal(blockEnd(nestedHeredocText + '\n  """)', nestedHeredocText.length, "    ", "\n"),
    undefined);
  const unfinishedNative = 'expr("Label #{if true, do: "literal do';
  assert.equal(blockEnd(unfinishedNative, unfinishedNative.length, "    ", "\n"), undefined);
  const multilineUnfinished = 'expr(\n  "Label #{if true, do: "literal do';
  assert.equal(blockEnd(multilineUnfinished, multilineUnfinished.length, "    ", "\n"), undefined);
  const quotedTriplet = 'expr("""\n  Title #{title} and """\n  literal do';
  assert.equal(blockEnd(quotedTriplet + '\n  """)', quotedTriplet.length, "    ", "\n"), undefined);
  const literalMarker = 'description "Literal #{unfinished"\nattributes do';
  assert.equal(blockEnd(literalMarker, literalMarker.length, "    ", "\n")?.text, "\n    \nend");
  checks += 6;

  const quoted = [
    'resource do',
    String.raw`  description "plain \x41 and \u{1F600}` + "\\",
    '    do',
    '    still string"',
    'end',
  ].join("\n");
  expect(quoted, String.raw`\x41`, "constant.character.escape", "string.quoted.double");
  expect(quoted, String.raw`\u{1F600}`, "constant.character.escape", "string.quoted.double");
  expect(quoted, "    do", "string.quoted.double");
  expect(quoted, "end", "keyword.control.elixir", "keyword.control.block.end");
  expect(String.raw`default :"\x41"`, String.raw`\x41`, "constant.character.escape", "constant.other.symbol");
  expect(String.raw`expr(f"\u{1F600} #{1}")`, String.raw`\u{1F600}`,
    "constant.character.escape", "string.quoted.double.template");

  const insideQuoted = quoted.indexOf("    do") + "    do".length;
  assert.equal(blockEnd(quoted, insideQuoted, "    ", "\n"), undefined);
  const afterQuoted = quoted + "\nattributes do";
  assert.equal(blockEnd(afterQuoted, afterQuoted.length, "    ", "\n")?.text, "\n    \nend");
  const afterMalformedStruct = 'expr(%"invalid)\nattributes do';
  assert.equal(blockEnd(afterMalformedStruct, afterMalformedStruct.length, "    ", "\n")?.text, "\n    \nend");
  checks += 3;

  const capture = "attribute :uuid, :uuid, default: &Ash.UUID.generate/0";
  expect(capture, "&", "keyword.operator", "meta.function.reference");
  expect(capture, "Ash.UUID", "support.type", "meta.function.reference");
  expect(capture, "generate", "support.function", "meta.function.reference");
  expect(capture, "0", "constant.numeric", "meta.function.reference");
  expect("change before_action(&__MODULE__.Hooks.stamp/2)", "__MODULE__.Hooks",
    "support.type", "meta.function.reference");
  expect("expr(fragment(&:erlang.abs/1, -3))", ":erlang",
    "support.type", "meta.function.reference");

  expect('@constraints [max_length: 15]', '@constraints', 'variable.other.constant');
  expect('attribute :title, :string, constraints: @constraints', '@constraints', 'variable.other.constant');
  expect('expr(^@max_length - string_length(title))', '@max_length', 'variable.other.constant');

  expect("alias MyApp.Blog.Comment, as: Entry", "alias", "keyword.declaration");
  expect("resource Example.Post do\n  alias MyApp.Blog.{Comment, Author}\nend",
    "alias", "keyword.declaration", "meta.block");
  expect("alias MyApp.Blog.Comment, as: Entry", "as", "variable.parameter.option");

  const insideCharlist = "description 'line\n    do";
  assert.equal(blockEnd(insideCharlist, insideCharlist.length, "    ", "\n"), undefined);
  checks++;

  const sigilDelimiters = [
    ["/", "/"], ['"', '"'], ["'", "'"], ["|", "|"], ["(", ")"],
    ["[", "]"], ["{", "}"], ["<", ">"], ['"""', '"""'], ["\x27\x27\x27", "\x27\x27\x27"],
  ];
  for (const sigil of ["~i", "~r", "~R", "~s", "~S", "~c", "~C", "~w", "~W", "~D", "~T", "~N", "~U"]) {
    for (const [open, close] of sigilDelimiters) {
      const inside = `description ${sigil}${open}\n    do`;
      const closed = inside + `\n    end\n    ${close}`;
      for (const source of [inside, closed]) {
        assert.equal(blockEnd(source, inside.length, "    ", "\n"), undefined, inside);
        checks++;
      }

      const nextBlock = closed + "\nattributes do";
      assert.equal(blockEnd(nextBlock, nextBlock.length, "    ", "\n")?.text, "\n    \nend");
      checks++;
    }
  }

  const sigilsAfterBlock = [
    'description ~S{\n    end\n}',
    'description ~i"note"end',
    'calculate text, string, expr(f"#{~s|} and end|}")',
    'calculate text, string, expr(f"#{~S"""\n} and end\n"""}")',
    String.raw`description ~s{escaped \} end}`,
    "description ~s\x27\x27\x27\r\n    end\r\n\x27\x27\x27",
  ];
  for (const source of sigilsAfterBlock) {
    const block = "attributes do";
    assert.equal(blockEnd(block + "\n" + source, block.length, "    ", "\n")?.text, "\n    \nend");
    checks++;
  }

  const optionSample = 'expr(if(active?, do: "end", else: :do))';
  for (const offset of [optionSample.indexOf("do:"), optionSample.indexOf('end"'), optionSample.indexOf(":do") + 1]) {
    assert.equal(tokenMetadata(optionSample, offset) & (1 << 10), 0);
    checks++;
  }
  const keywordBlocks = 'resource Demo do attributes do attribute payload, map, default: %{phase: :end} end end';
  expect(keywordBlocks, "attributes", "keyword.control.section", "meta.block");
  expect(keywordBlocks, "payload", "variable.other.property", "meta.block");
  expect(keywordBlocks, "%{", "punctuation.section.map.begin", "meta.map");
  expect(keywordBlocks, ":end", "constant.other.symbol", "meta.map");
  expect('expr(if(active?, do: "end", else: "do"))', "do", "variable.parameter.option", "meta.call");
  const expressionBody = 'expr(do: "Score " <> type(points, :string))';
  expect(expressionBody, "do", "variable.parameter.option", "meta.expression");
  expect(expressionBody, "points", "variable.other.property", "meta.expression");
  assert.equal(tokenMetadata(expressionBody, expressionBody.indexOf("do:")) & (1 << 10), 0);
  checks++;
  expect("resource Demo do end\nresource Next do end", "Next", "entity.name.type");
  assert.equal(tokenize(keywordBlocks).ruleStack.depth, 1);
  checks++;
  expect(commentLike, "resource", "keyword.control.section", "meta.block");
  expect(commentLike, "SparkExamples.Reviews", "support.type", "meta.block");
  expect("domain Fixture { domain { description \"A domain\" } }", "domain", "keyword.control.section");
  expect("domain Fixture { resources { resource App.Post } }", "App.Post", "support.type", "meta.block");
  expect("reactor Fixture { ash { default_domain App.Domain }; middlewares {} }", "ash", "keyword.control.section");
  expect("reactor Fixture { ash { default_domain App.Domain }; middlewares {} }", "middlewares", "keyword.control.section");
  expect("fragment App.Shared for resource", "resource", "storage.type.fragment");
  const sectionValue = "resource App.Post { attributes { attribute kind, atom, default: domain\n} }";
  assert(!tokenize(sectionValue).tokens.some(token =>
    token.text === "domain" && token.scopes.includes("keyword.control.section.ash-spark")
  ), "Section names used as option values must stay ordinary values");
  checks++;
  expect(commentLike, "user_id", "variable.other.property", "meta.expression");
  const fieldReferences = 'expr((price * quantity, %{total: subtotal, items: [tax]}))';
  expect(fieldReferences, "price", "variable.other.property", "meta.tuple");
  expect(fieldReferences, "quantity", "variable.other.property", "meta.expression");
  expect(fieldReferences, "total", "variable.parameter.option", "meta.map");
  expect(fieldReferences, "subtotal", "variable.other.property", "meta.map");
  expect(fieldReferences, "tax", "variable.other.property", "meta.list");
  expect(tags, "position", "variable.other.property", "meta.expression");
  expect(literals, "read", "variable.other.property", "meta.expression");
  expect(literals, "integer", "variable.other.property", "meta.expression");
  expect(literals, "integer", "storage.type", "meta.block");
  expect('expr(not read or integer in [1, 3] and date != nil)', "not", "keyword.operator", "meta.expression");
  expect('expr(not read or integer in [1, 3] and date != nil)', "nil", "constant.language", "meta.expression");
  expect("expr(accepts?(integer: read))", "accepts?", "support.function", "meta.expression");
  expect("expr(accepts?(integer: read))", "integer", "variable.parameter.option", "meta.expression");
  expect('expr(note == "draft review")', "draft review", "string.quoted.double", "meta.expression");
  expect('expr(metadata[:account]["id"])', ":account", "constant.other.symbol", "meta.list");
  expect('expr(metadata[:account]["id"])', "id", "string.quoted.double", "meta.expression");
  expect('expr(^context([:scores, 42, {:kind, "public"}]))', "42", "constant.numeric", "meta.list");
  expect('expr(^context([:scores, 42, {:kind, "public"}]))', "public", "string.quoted.double", "meta.tuple");
  expect("expr(price # base price\n  * quantity)", "# base price", "comment.line.number-sign",
    "meta.expression");
  assert(!tokenize("accept [price]").tokens.some(token =>
    token.text === "price" && token.scopes.includes("variable.other.property.ash-spark")
  ), "Bare values outside expr must keep their existing scopes");
  checks++;
  expect(commentLike, "group", "variable.other.property", "meta.relationship.path");
  expect(commentLike, "memberships", "variable.other.property", "meta.relationship.path");
  expect(commentLike, "has_memberships", "variable.other.property", "meta.block");
  expect(commentLike, ":expected_comment", "variable.other.property", "meta.block");
  expect(commentLike, "expected_comment", "string.quoted.double", "meta.call");
  const atomicUpdate = "change atomic_update(points, expr(atomic_ref(:points) * 2))";
  expect(atomicUpdate, "atomic_update", "support.function", "meta.call");
  expect(atomicUpdate, "atomic_ref", "support.function", "meta.expression");
  expect(atomicUpdate, ":points", "constant.other.symbol", "meta.call");
  expect(commentLike, "group_active_members", "variable.other.property", "meta.block");
  expect(commentLike, "group_membership_labels", "variable.other.property", "meta.block");
  expect(commentLike, "uniq?", "variable.parameter.option", "meta.block");
  expect(commentLike, "include_nil?", "variable.parameter.option", "meta.block");
  expect(commentLike, "SparkExamples.Groups.Membership", "support.type", "meta.block");
  expect(commentLike, "SparkExamples.Groups.Membership", "support.type", "meta.call");
  expect(commentLike, "Membership", "support.type", "meta.module.path");
  expect(commentLike, "group_id", "variable.other.property", "meta.relationship.path");
  const correlatedExists = "expr(comment.bite.exists(group.memberships, user_id == actor.id))";
  expect(correlatedExists, "comment", "variable.other.property", "meta.relationship.path");
  expect(correlatedExists, "bite", "variable.other.property", "meta.relationship.path");
  expect(correlatedExists, ".", "punctuation.separator", "meta.relationship.path");
  expect(correlatedExists, "exists", "support.function", "meta.call");
  expect("expr(review.title())", "review", "variable.other.property", "meta.relationship.path");
  expect("expr(comment.\n bite.exists(group.memberships))", "bite", "variable.other.property",
    "meta.relationship.path");
  expect("expr(comment.bite.exists(group.memberships))\nresource App.Next {}", "App.Next",
    "entity.name.type");
  expect(commentLike, "# Follow the group through this comment's bite.", "comment.line.number-sign",
    "meta.relationship.path");
  expect("expr(comment.bite.\n  group_name())", "group_name", "support.function", "meta.call");
  expect("expr(comment.\r\n  bite.id)", "id", "variable.other.property", "meta.relationship.path");
  expect("expr(comment.\n)\nresource App.Next {}", "App.Next", "entity.name.type");
  expect(commentLike, ":user", "variable.other.property");
  expect(commentLike, "active_members", "variable.other.property", "meta.block");
  expect(commentLike, "join_filter", "keyword.control", "meta.block");
  expect("join_filter comment.bite.group.memberships, expr(status == :active)",
    "memberships", "variable.other.property", "meta.relationship.path");
  const wrappedCall = "expr(parent_score. # Use the parent calculation.\n range(factor: 2) > 0)";
  expect(wrappedCall, "range", "support.function", "meta.call");
  expect(wrappedCall, "range", "support.function", "meta.relationship.path");
  expect(wrappedCall, "# Use the parent calculation.", "comment.line.number-sign", "meta.relationship.path");
  assert(!tokenize(wrappedCall).tokens.some(token =>
    token.text === ">" && token.scopes.includes("meta.relationship.path.ash-spark")
  ), "The relationship scope must close after the call");
  checks++;
  expect("expr(actor.context.range)", "context", "variable.other.property", "meta.relationship.path");
  const explicitCall = "calculations { calculate doubled, integer,\n  expr(call (:range, factor: 2))\n}";
  expect(explicitCall, "call", "support.function.expression", "meta.call");
  expect(explicitCall, ":range", "constant.other.symbol", "meta.call");
  expect(explicitCall, "factor", "variable.parameter.option", "meta.call");
  expect('expr(call(:"review-count", factor: 3))', "review-count", "constant.other.symbol", "meta.call");
  expect('expr(call(:"review.count", factor: 4))', "review.count", "constant.other.symbol", "meta.call");
  expect(commentLike, "first", "keyword.declaration", "meta.block");
  expect(commentLike, ':"reviewed-comment-id"', "variable.other.property", "meta.block");
  expect('actions { create :"publish-item" {} }', ':"publish-item"', "entity.name.function");
  expect('attributes { uuid_v7_primary_key :id; create_timestamp inserted_at }', ":id", "variable.other.property");
  expect('attributes { uuid_v7_primary_key :id; create_timestamp inserted_at }', "inserted_at", "variable.other.property");
  expect('attributes { id uuid primary_key }', "id", "variable.other.property");
  for (const source of ["expr(count + first)", "defaults [read, create: [title]]", "accept [first, count]"]) {
    assert(!tokenize(source).tokens.some(token =>
      token.scopes.includes("keyword.declaration.ash-spark")
    ), `References inside ${source} must stay ordinary references`);
    checks++;
  }
  expect(commentLike, ":create", "entity.name.function");
  expect(commentLike, ":active", "constant.other.symbol");
  expect(commentLike, "actor", "variable.language");
  expect("    ranking { threshold 10 }", "ranking", "entity.name.section");
  expect("    use_options { extensions [MyApp.Search] }", "use_options", "keyword.control.section");
  const inlineUseOptions = "    use_options domain: App.Blog, primary_read_warning?: false";
  expect(inlineUseOptions, "use_options", "keyword.control.section");
  expect(inlineUseOptions, "domain", "variable.parameter.option");
  expect(inlineUseOptions, "primary_read_warning?", "variable.parameter.option");
  expect("    domain MyApp.Blog external", "external", "keyword.control");
  expect("attributes\n{\n    id uuid primary_key\n}", "id", "variable.other.property");
  expect("attributes { subtype_of string }", "subtype_of", "variable.other.property", "meta.block");
  expect("attributes { attribute title, string { description string } }", "description",
    "variable.parameter.option", "meta.block");
  expect("attribute amount, decimal, default:decimal(\"10.10\")", "decimal", "support.function.type");
  expect('expr(balance + ^Decimal.new("0.0816"))', "Decimal.new", "support.function.type");
  expect('expr(balance + ^Elixir.Decimal.from_float(0.0816))',
    "Elixir.Decimal.from_float", "support.function.type");
  expect('expr(balance + ^Elixir.Decimal.new("0.0816"))',
    "Elixir.Decimal.new", "support.function.type");
  expect('load [author: Elixir.Ash.Query.filter(Author, active?)]',
    "Elixir.Ash.Query.filter", "support.function");
  expect('attribute label, :ci_string, default: Ash.CiString.new("Draft", :upper)',
    "Ash.CiString.new", "support.function.type");
  expect('argument window, :range, default: Ash.Range.empty()',
    "Ash.Range.empty", "support.function.type");
  expect("attribute delay, duration, default: Duration.new!([minute: 5])",
    "Duration.new!", "support.function.type");
  expect("load [comments: Ash.Query.build(Example.Comment, sort: [title: :asc])]",
    "Ash.Query.build", "support.function", "meta.call");
  expect("load [comments: Ash.Query.for_read(Ash.Query.new(Example.Comment), :read)]",
    "Ash.Query.new", "support.function", "meta.call");
  expect("load [comments: Ash.Query.for_read(Ash.Query.new(Example.Comment), :read)]",
    "Ash.Query.for_read", "support.function", "meta.call");
  expect("load [comments: Comment |> Ash.Query.filter do\n  published?\nend]",
    "Ash.Query.filter", "support.function");
  for (const stage of ["filter", "filter_input", "sort", "sort_input", "default_sort",
    "distinct", "distinct_sort", "limit", "offset", "page", "timeout", "lock", "unset", "load",
    "unload", "load_calculation_as", "load_through", "select", "deselect", "ensure_selected", "aggregate", "calculate",
    "set_argument", "set_arguments", "delete_argument", "set_context", "put_context", "set_domain",
    "set_tenant", "as_of", "before_transaction", "around_transaction", "after_transaction",
    "before_action", "after_action", "authorize_results", "combination_of", "Combination.base", "Combination.union", "Combination.union_all",
    "Combination.except", "Combination.intersect"]) {
    const name = `Ash.Query.${stage}`;
    expect(`load [comments: Example.Comment |> ${name}(:title)]`,
      name, "support.function", "meta.call");
  }
  expect("change Ash.Resource.Change.Builtins.before_transaction(&Example.Hook.run/2)",
    "Ash.Resource.Change.Builtins.before_transaction", "support.function", "meta.call");
  expect("prepare Elixir.Ash.Resource.Preparation.Builtins.after_action(&Example.Hook.run/3)",
    "Elixir.Ash.Resource.Preparation.Builtins.after_action", "support.function", "meta.call");
  expect("validate Ash.Resource.Validation.Builtins.present(:title)",
    "Ash.Resource.Validation.Builtins.present", "support.function", "meta.call");
  expect("authorize_if Ash.Policy.Check.Builtins.private_action?()",
    "Ash.Policy.Check.Builtins.private_action?", "support.function", "meta.call");
  expect("run Elixir.Ash.Resource.Actions.Implementation.Builtins.reactor(Example.Flow)",
    "Elixir.Ash.Resource.Actions.Implementation.Builtins.reactor", "support.function", "meta.call");
  expect("calculate :label, :string, Ash.Resource.Calculation.Builtins.concat([:title])",
    "Ash.Resource.Calculation.Builtins.concat", "support.function", "meta.call");
  expect("execution do timeout :timer.seconds(30) end", ":timer.seconds", "support.function.type");
  expect("default :timer.seconds", ":timer.seconds", "constant.other.symbol");
  expect("attribute due, date, allow_nil?:false", "false", "constant.language");
  expect("attribute tags, :array", ":array", "constant.other.symbol");
  expect("defaults [read, create: :*]", ":*", "constant.other.symbol");
  expect('expr(extra[:"external-id"])', "external-id", "constant.other.symbol");
  expect("expr(2.5e-4 * rate)", "2.5e-4", "constant.numeric");
  const description = String.raw`description "\"quoted\" # inside" # comment`;
  expect(description, "# comment", "comment.line.number-sign");
  expect(description, String.raw`\"`, "constant.character.escape");

  expect("expr(actor.settings.region)", "settings", "variable.other.property", "meta.call");
  expect("expr(actor.context.range)", "actor", "variable.language", "meta.call");
  expect("expr(actor.context.range)", "context", "variable.other.property", "meta.call");
  expect("expr(actor.context.range)", "range", "variable.other.property", "meta.call");
  expect("expr(range.read)", "range", "variable.other.property", "meta.call");
  expect("expr(range.read)", "read", "variable.other.property", "meta.call");
  expect("expr(record.enabled!=true)", "!=", "keyword.operator", "meta.call");
  expect("expr(actor.\n  range)", "actor", "variable.language", "meta.relationship.path");
  expect("expr(actor.\n  context.range)", "context", "variable.other.property", "meta.relationship.path");
  expect("expr(actor.\n  context.\n  range)", "context", "variable.other.property", "meta.relationship.path");
  expect("expr(range.\n  read)", "range", "variable.other.property", "meta.relationship.path");
  expect("expr(range.\n  enabled!=true)", "!=", "keyword.operator", "meta.call");
  expect(literals, "context", "variable.other.property", "meta.relationship.path");
  expect(literals, "range", "variable.other.property", "meta.relationship.path");
  expect(literals, "literal_state", "variable.other.property", "meta.block");
  expect(literals, "calculation", "variable.parameter.option", "meta.block");
  expect(literals, ":archived", "constant.other.symbol", "meta.call");
  expect(literals, "state", "variable.other.property", "meta.call");
  expect("expr(1 < 2 && not false || true)", "&&", "keyword.operator", "meta.call");
  expect("expr(1 < 2 && not false || true)", "||", "keyword.operator", "meta.call");

  expect(literals, "|>", "keyword.operator", "meta.call");
  expect(literals, "call", "support.function.expression", "meta.call");
  expect(literals, "actor", "support.function", "meta.call");
  expect(literals, "state", "string.quoted.double", "meta.call");
  expect(literals, ":string_downcase", "constant.other.symbol", "meta.call");
  expect("expr(42 |> call(:type, :string))", "|>", "keyword.operator", "meta.call");
  expect("expr(42 |> call(:type, :string))", ":type", "constant.other.symbol", "meta.call");

  const multiline = `resource Fixture {
    actions {
      read list {
        filter expr(
          exists(
            author.memberships,
            role == :active && get_path(
              %{note: "a } bracket", flag: true},
              :flag
            )
          )
        )
      }
      create publish {}
    }
  }`;
  expect(multiline, "flag", "variable.parameter.option", "meta.map");
  expect(multiline, ":flag", "constant.other.symbol", "meta.call");
  expect(multiline, "publish", "entity.name.function", "meta.block");
  expect(multiline, "}", "punctuation.section.block.end", "meta.block");

  const nested = `expr(cond(
    "create publication" == note => [read list],
    true => %"invalid only affects this line
  ))
  attributes { uuid_primary_key id }`;
  const falseDeclarations = tokenize(nested).tokens.filter(token =>
    token.scopes.at(-1) === "entity.name.function.ash-spark"
  );
  assert.deepEqual(falseDeclarations, [], "Expressions must not highlight declaration names");
  checks++;
  expect(nested, "attributes", "keyword.control.section");

  expect(literals, "attributes", "keyword.control.section", "meta.block");
  const expressionSort = "prepare build(sort: [(calc(parent_score.points, type: integer), :desc)])";
  expect(expressionSort, "calc", "support.function.expression", "meta.call");
  expect(expressionSort, "points", "variable.other.property", "meta.call");
  expect(expressionSort, "type", "variable.parameter.option", "meta.call");
  const arithmeticSort = "prepare build(sort: [calc(\n # score expression\n max(read, points), type: integer)])";
  expect(arithmeticSort, "max", "support.function", "meta.expression");
  expect(arithmeticSort, "read", "variable.other.property", "meta.expression");
  expect(arithmeticSort, "points", "variable.other.property", "meta.expression");
  expect(arithmeticSort, "# score expression", "comment.line.number-sign", "meta.expression");
  expect(arithmeticSort, "integer", "storage.type", "meta.call");
  expect("sort [calc(score, type: integer, constraints: [min: 0])]", "min",
    "variable.parameter.option", "meta.list");
  expect("sort [calc(score)]\nresource App.Next {}", "App.Next", "entity.name.type");
  expect("sort [calc(type: integer)]\nresource App.Next {}", "App.Next", "entity.name.type");
  assert.equal(tokenize(arithmeticSort).ruleStack.depth, 1);
  checks++;

  expect(literals, ":array", "constant.other.symbol", "meta.tuple");
  expect(literals, "SparkExamples.Literals.Tag", "support.type", "meta.struct");
  expect(literals, "scheme", "variable.parameter.option", "meta.struct");
  expect('attribute pair, tuple, default: {"draft", 1}', "{",
    "punctuation.section.tuple.begin", "meta.tuple");
  expect("expr({{}, {enabled?}})\nresource App.Next {}", "App.Next", "entity.name.type");
  expect("change {Ash.Resource.Change.SetAttribute, []}", "Ash.Resource.Change.SetAttribute",
    "support.type", "meta.tuple");
  expect('manual {implementation("posts:priority-tags"), [max_position: 1]}',
    "max_position", "variable.parameter.option", "meta.tuple");
  expect("attributes { attribute :age, :integer }", "{",
    "punctuation.section.block.begin", "meta.block");
  expect("expr(%URI{port: 80})", "port", "variable.parameter.option", "meta.struct");
  expect("expr(%URI{port: 80})", "}", "punctuation.section.struct.end", "meta.struct");
  expect(literals, "items", "variable.parameter.option", "meta.list");
  expect(literals, "range", "storage.type", "meta.block");
  expect(literals, "range", "support.function.type", "meta.call");
  expect(literals, "bounds", "variable.parameter.option", "meta.call");
  expect(literals, ":empty", "constant.other.symbol", "meta.call");
  expect(literals, ":start", "constant.other.symbol", "meta.call");
  expect(literals, ":end", "constant.other.symbol", "meta.call");
  expect(literals, "Draft # content", "string.quoted.triple", "meta.block");
  expect(literals, 'Path C:\\scratch and "quotes".', "string.quoted.triple", "meta.block");
  expect(literals, "Second line", "string.quoted.triple", "meta.call");
  expect(literals, "rate", "variable.other.property", "meta.block");
  expect(literals, "bytes", "support.function.type", "meta.call");
  expect(literals, "0b0", "constant.numeric", "meta.call");
  expect(literals, "0xFF", "constant.numeric", "meta.call");
  expect(literals, "0o101", "constant.numeric", "meta.call");
  expect(literals, "1_000_000", "constant.numeric", "meta.block");
  expect(literals, "0x2_F", "constant.numeric", "meta.block");
  expect("attribute offset, integer, default: -0x2_F", "-", "keyword.operator");
  expect("expr(capacity -0x10)", "-", "keyword.operator", "meta.call");
  expect("expr(capacity -0x10)", "0x10", "constant.numeric", "meta.call");
  expect("expr(-2.5e-4)", "2.5e-4", "constant.numeric", "meta.call");
  expect("expr(1e-2 - -3)", "1e-2", "constant.numeric", "meta.call");
  expect("expr(1e-2 - -3)", "3", "constant.numeric", "meta.call");
  expect(literals, "2.5_00e-0_4", "constant.numeric", "meta.block");
  expect("expr(capacity-0x10)", "-", "keyword.operator", "meta.call");
  expect("expr(capacity-0x10)", "0x10", "constant.numeric", "meta.call");
  for (const source of ["default 1__000", "default 0b102", "default 0x_FF", "default 0o8", "default 2.5__0", "default 2e__4"]) {
    assert(!tokenize(source).tokens.some(token => token.scopes.includes("constant.numeric.ash-spark")),
      "Malformed numeric literals must not highlight a numeric prefix");
    checks++;
  }
  expect("expr(bytes(0, 255, 65))", "255", "constant.numeric", "meta.call");
  expect("attributes { attribute encoded, binary, default:\n  bytes (255)\n}",
    "bytes", "support.function.type", "meta.call");
  expect(literals, "balance", "variable.other.property");
  expect(literals, "# Read the symbol key from the map.", "comment.line.number-sign", "meta.call");
  expect(literals, "# Keep the nested key on its own line.", "comment.line.number-sign", "meta.call");
  expect(literals, ":details", "constant.other.symbol", "meta.list");
  expect(literals, ":delta", "constant.other.symbol", "meta.list");
  const membership = "expr(capacity not # comment inside the operator\n in [10, 100])";
  expect(membership, "not", "keyword.operator", "meta.call");
  expect(membership, "in", "keyword.operator", "meta.call");
  expect(membership, "# comment inside the operator", "comment.line.number-sign", "meta.call");
  expect(literals, "description", "variable.parameter.option", "meta.block");
  expect("attributes { attribute title, string { allow_nil? false } }",
    "allow_nil?", "variable.parameter.option", "meta.block");
  expect("domain App { authorization { authorize :by_default } }",
    "authorize", "variable.parameter.option", "meta.block");
  expect("search { threshold 10; where expr(score > 0) }",
    "threshold", "variable.parameter.option", "meta.block");
  expect("search { threshold 10; where expr(score > 0) }",
    "where", "variable.parameter.option", "meta.block");
  expect(commentLike, "authorize_if", "keyword.control", "meta.block");
  expect("field_policies { field_policy [title] { authorize_if always() } }",
    "field_policy", "keyword.control", "meta.block");
  expect("expr(upper(score) == title)", "upper", "support.function", "meta.call");
  expect("calculations { calculate size, integer,\n  expr (string_length(name))\n}",
    "expr", "support.function", "meta.call");
  expect("attributes { attribute descriptor, tuple { default (label, 1) } }",
    "default", "variable.parameter.option", "meta.block");
  const expressionValue = "expr(allow_nil? and description == title)";
  assert(!tokenize(expressionValue).tokens.some(token =>
    token.scopes.includes("variable.parameter.option.ash-spark")
  ), "A standalone option scope must not leak into expressions");
  checks++;
  expect(literals, "display-name", "variable.parameter.option", "meta.map");
  expect(literals, ":flag", "variable.parameter.option", "meta.map");
  expect('values [:"ready-to-publish": [label: "Ready"]]', "ready-to-publish", "variable.parameter.option", "meta.list");
  expect(literals, "read", "string.quoted.double", "meta.map");
  expect(literals, "range", "variable.parameter.option", "meta.map");
  expect(literals, "delete", "string.quoted.double", "meta.map");
  expect(literals, ":range", "constant.other.symbol", "meta.list");
  expect(literals, ":destroy", "constant.other.symbol", "meta.map");
  expect('expr(%{"read" :[1], range :42})', "read", "variable.parameter.option", "meta.map");
  expect('expr(%{"read" :[1], range :42})', "range", "variable.parameter.option", "meta.map");
  expect('accept [:read, :"delete"]', ":read", "constant.other.symbol", "meta.list");
  expect('accept [:read, :"delete"]', "delete", "constant.other.symbol", "meta.list");
  expect('define delete_post, action ::destroy', ":destroy", "variable.function");
  expect(literals, "constraints", "variable.parameter.option", "meta.block");
  expect("    attribute :café, :string", ":café", "variable.other.property");
  expect("    create publier_été do", "publier_été", "entity.name.function");
  expect("    filter expr(auteur_été.名 == 利用者)", "名", "variable.other.property", "meta.expression");
  expect("    filter expr(auteur_été.名 == 利用者)", "利用者", "variable.other.property", "meta.expression");
  expect(literals, "?名", "constant.character");
  expect(literals, "?😀", "constant.character", "meta.bitstring");
  expect(literals, String.raw`?\t`, "constant.character", "meta.expression");
  expect(literals, "?#", "constant.character", "meta.bitstring");
  expect(literals, "?}", "constant.character", "meta.interpolation");
  expect(literals, "enabled?", "variable.other.property", "meta.interpolation");
  expect(literals, "<<", "punctuation.section.bitstring.begin", "meta.expression");
  expect(literals, ">>", "punctuation.section.bitstring.end", "meta.expression");
  expect(literals, "0x1234", "constant.numeric", "meta.bitstring");
  expect(literals, "utf16", "storage.modifier.bitstring", "meta.bitstring");
  expect(literals, "size", "storage.modifier.bitstring", "meta.bitstring");
  expect(literals, "::", "punctuation.separator", "meta.bitstring");
  for (const offset of [0, 3]) {
    assert(tokenMetadata("<<1>>", offset) & (1 << 10));
    checks++;
  }
  expect("expr(1 < 2 and 2 > 1)", ">", "keyword.operator", "meta.expression");
  expect(literals, "microsecond", "variable.parameter.option", "meta.call");
  expect(literals, "^#}", "string.regexp", "meta.expression");
  expect(literals, String.raw`\p`, "constant.character.escape", "string.regexp");
  expect("validate match(:path, ~r/root/i) # note", "/i", "string.regexp", "meta.call");
  expect("validate match(:path, ~R/^#{tag}$/i) # note", "^#{tag}$", "string.regexp", "meta.call");
  expect("validate match(:path, ~R/^#{tag}$/i) # note", "# note", "comment.line.number-sign");
  expect('validate match(:path, Regex.compile!("draft", [:caseless]))',
    "Regex.compile!", "support.function.type", "meta.call");
  expect("validate match(:path, ~r/root/i) # note", "# note", "comment.line.number-sign");
  const alternateRegexes = [
    '~r"^/path/#tag$"i', "~r'^/path/#tag$'i", "~r|^/path/#tag$|i",
    "~r(^/path/#tag$)i", "~r[^/path/#tag$]i", "~r{^/path/#tag$}i", "~r<^/path/#tag$>i",
  ];
  for (const literal of alternateRegexes) {
    const line = `validate match(:path, ${literal}) # after regex`;
    expect(line, "^/path/#tag$", "string.regexp", "meta.call");
    expect(line, "# after regex", "comment.line.number-sign");
  }
  expect(String.raw`validate match(:path, ~r{a\}b})`, String.raw`\}`, "constant.character.escape", "string.regexp");
  expect('validate match(:path, ~r"^first\nsecond$"i) # after regex', "second$", "string.regexp", "meta.call");
  expect('validate match(:path, ~r"""\n  ^/path$\n  """i) # note', "  ^/path$", "string.regexp", "meta.call");
  expect(String.raw`expr(f"#{if matches?(path, ~r{#\}tag}) do path end}")`, "tag", "string.regexp", "meta.interpolation");
  expect('description ~S|Use "#{name}" literally| # comment', 'Use "#{name}" literally', "string.quoted.other.sigil");
  expect('description ~s|A # character| # comment', "A # character", "string.quoted.other.sigil");
  expect('description ~s|A # character| # comment', "# comment", "comment.line.number-sign");
  expect(String.raw`expr(~c<élan\n>)`, String.raw`\n`, "constant.character.escape", "string.quoted.other.sigil");
  expect('description ~S"""\n  Use # placeholders\n  """ # comment', "  Use # placeholders", "string.quoted.other.sigil");
  expect('accept ~w|title body|a # comment', "title body", "string.other.words");
  expect(literals, "Føø", "string.quoted.other.ci", "meta.block");
  expect(literals, String.raw`\}`, "constant.character.escape", "string.quoted.other.ci");
  expect(literals, String.raw`\n`, "constant.character.escape", "string.quoted.other.ci");
  expect(literals, '            FoO "quoted"', "string.quoted.other.ci", "meta.expression");
  expect(literals, "MiXeD", "string.quoted.other.ci", "meta.expression");
  expect(literals, "}#Føø", "string.quoted.other.ci", "meta.interpolation");
  expect(literals, '"u', "string.quoted.double.ci", "meta.block");
  expect(literals, '"l', "string.quoted.double.ci", "meta.expression");
  expect(literals, '}#Føø', "string.quoted.double.ci", "meta.interpolation");
  expect(literals, "                balance checkpoints", "string.other.words", "meta.block");
  expect(literals, "]a", "string.other.words", "meta.block");
  expect(literals, String.raw`\)`, "constant.character.escape", "string.other.words");
  expect(literals, "]c", "string.other.words", "meta.expression");
  expect(literals, "~D[2026-12-04]", "constant.other.temporal", "meta.block");
  expect(literals, "~T[08:30:00]", "constant.other.temporal", "meta.block");
  expect(literals, "~N[2026-12-04 17:30:00]", "constant.other.temporal", "meta.block");
  for (const method of ["Date.new!", "Date.from_iso8601!", "Time.new!", "Time.from_iso8601!",
    "NaiveDateTime.new!", "NaiveDateTime.from_iso8601!", "DateTime.new!", "DateTime.from_naive!",
    "Elixir.DateTime.from_unix!"]) {
    expect(`attribute stamp, :term, default: ${method}(42)`, method, "support.function.type", "meta.call");
  }
  expect(literals, "~U[2026-12-04 08:30:00Z]", "constant.other.temporal", "meta.block");
  expect("expr(~D[2026-12-01])", "~D[2026-12-01]", "constant.other.temporal", "meta.expression");
  expect("expr(~T[08:30:00", "~T[08:30:00", "constant.other.temporal", "meta.expression");
  for (const literal of [
    '~D"2026-12-04"', "~D'2026-12-04'", "~D/2026-12-04/", "~D(2026-12-04)",
    "~T<08:30:00>", "~N{2026-12-04 17:30:00 Calendar.ISO}", "~U|2026-12-04 08:30:00Z|",
  ]) {
    const line = `expr(${literal}) # after literal`;
    expect(line, literal, "constant.other.temporal", "meta.expression");
    expect(line, "# after literal", "comment.line.number-sign");
  }
  expect(literals, "% {", "punctuation.section.map.begin", "meta.map");
  expect(literals, ":app.mode", "constant.other.symbol", "meta.list");
  expect(literals, "enabled?", "variable.other.property", "meta.call");
  expect(literals, "enabled?", "variable.other.property", "meta.tuple");
  expect(literals, "snapshot", "variable.other.property", "meta.block");
  expect(literals, "# Keep the empty tuple on multiple lines.", "comment.line.number-sign", "meta.tuple");
  expect("expr(())", "(", "punctuation.section.tuple.begin", "meta.expression");
  expect("expr(())", ")", "punctuation.section.tuple.end", "meta.expression");
  expect("expr((()))\nresource App.Next {}", "App.Next", "entity.name.type");
  expect("expr(review.enabled?)", "enabled?", "variable.other.property", "meta.call");
  expect("expr(enabled!=true)", "!=", "keyword.operator", "meta.call");
  expect("expr(review.required!(title, %{name: :title}))", "required!", "support.function", "meta.call");
  expect('expr(%{:"external-id" => "value"})', "external-id", "constant.other.symbol", "meta.map");
  expect('expr(%{"external-id": "symbol key"})', "external-id", "variable.parameter.option", "meta.map");
  expect(literals, "source-key", "string.quoted.double", "meta.map");
  expect(String.raw`expr(%{"escaped\"key": true})`, String.raw`\"`,
    "constant.character.escape", "variable.parameter.option");
  expect('expr(%{"note" => "plain string", "score": points})',
    "score", "variable.parameter.option", "meta.map");
  expect('expr(%{"note" => "plain string", "score": points})',
    "plain string", "string.quoted.double", "meta.map");
  expect('attribute data, map, default: %{"key" : # continue on the next line\n value}',
    "key", "variable.parameter.option", "meta.map");
  expect(literals, "alternate_tag", "variable.other.property", "meta.block");
  expect(literals, "# Keep the decimal type on its own line.", "comment.line.number-sign");

  expect(recursiveTypes, "SparkExamples.Types.RecursiveRecord", "entity.name.type");
  expect(recursiveTypes, "payload", "variable.other.property", "meta.block");
  expect(recursiveTypes, "SparkExamples.Types.Tree", "entity.name.type");
  expect(recursiveTypes, "SparkExamples.Types.Tree", "support.type", "meta.block");
  expect(recursiveTypes, "SparkExamples.Types.Branch", "support.type", "meta.list");
  expect(recursiveTypes, "lazy_init?", "variable.parameter.option", "meta.block");
  expect(recursiveTypes, "array", "storage.type", "meta.tuple");
  expect(recursiveTypes, "max_length", "variable.parameter.option", "meta.list");
  expect(recursiveTypes, "union", "storage.type", "meta.block");
  expect(recursiveTypes, "true", "constant.language", "meta.block");

  expect(embeddedTypes, "typed_struct", "keyword.control.section", "meta.block");
  expect(embeddedTypes, "data_layer", "variable.parameter.option", "meta.block");
  expect(embeddedTypes, "embedded", "constant.language", "meta.block");
  expect("resource App.Summary { storage embedded }", "embedded", "constant.language", "meta.block");
  expect("resource App.Summary { use_options { data_layer :embedded } }",
    ":embedded", "constant.language", "meta.block");
  expect("resource App.Post { use_options { data_layer Ash.DataLayer.Ets } }",
    "Ash.DataLayer.Ets", "support.type", "meta.block");
  expect(embeddedTypes, "ets", "constant.language", "meta.block");
  expect(embeddedTypes, "SparkExamples.Composed.Summary", "entity.name.type");
  expect(embeddedTypes, "SparkExamples.Composed.Summary", "support.type");
  expect(embeddedTypes, "SparkExamples.Composed.Title", "support.type");
  assert(!tokenize("expr(storage embedded)").tokens.some(token =>
    token.scopes.at(-1) === "constant.language.ash-spark"
  ), "Storage declarations must only be highlighted in a DSL block");
  checks++;

  expect("attributes do: attribute(:title, :string)", "attributes", "keyword.control.section");
  expect("attributes do: attribute(:title, :string)", ":title", "variable.other.property", "meta.block.inline");
  expect("mnesia(do: table(:posts))", "do", "keyword.control.elixir", "meta.block.inline");
  expect("create(:publish, do: accept([]))", "do", "keyword.control.elixir", "meta.block.inline");
  expect("attributes do attribute(:title, :string) end", "attribute", "keyword.declaration");
  expect("attributes do attribute(:title, :string) end", ":title", "variable.other.property", "meta.call");
  expect('actions do read(\n  # Named read\n  :"find-post"\n) do end end', ':"find-post"',
    "entity.name.function", "meta.call");
  expect("calculations do calculate(:rank, :integer, expr(count(votes))) end",
    "count", "support.function", "meta.expression");
  expect("actions do update(:edit, primary?: true) do end end", "primary?",
    "variable.parameter.option", "meta.call");
  expect("attributes do timestamps() end", "timestamps", "keyword.declaration");
  expect("attributes do uuid_primary_key uuid end", "uuid_primary_key", "keyword.declaration");
  expect("belongs_to :parent, __MODULE__", "__MODULE__", "variable.language");
  expect("filter expr(^actor(:id) == author_id)", "^", "keyword.operator");
  expect("filter expr(points in ^[1, 2])", "^", "keyword.operator", "meta.expression");
  expect("filter expr(points in ^[1, 2])", "1", "constant.numeric", "meta.list");
  expect("expr(if active? do 1 else 0 end)", "if", "keyword.control.conditional");
  expect("expr(if active? do 1 else 0 end)", "do", "keyword.control.elixir");
  expect("expr(if active?, do: 1, else: 0)", "do", "variable.parameter.option");
  const groupedIf = "expr(if (points >= 10 or featured?) and visible?,\n  else: false, do: true)";
  expect(groupedIf, "if", "keyword.control.conditional");
  expect(groupedIf, "visible?", "variable.other.property", "meta.conditional");
  expect(groupedIf, "else", "variable.parameter.option", "meta.conditional");
  const expressionBlock = "filter expr do\n    title == :published\nend";
  expect(expressionBlock, "expr", "support.function");
  expect(expressionBlock, "do", "keyword.control.elixir");
  expect(expressionBlock, "title", "variable.other.property", "meta.expression");
  expect(expressionBlock, "end", "keyword.control.elixir");

  const binding = 'change implementation("posts:stamp")';
  expect(binding, "implementation", "support.function.binding", "meta.call.binding");
  expect(binding, "posts:stamp", "variable.other.binding", "meta.call.binding");
  const escapedBinding = String.raw`change implementation("posts:\"stamp")`;
  expect(escapedBinding, String.raw`\"`, "constant.character.escape", "meta.call.binding");
  expect(escapedBinding, "stamp", "variable.other.binding", "string.quoted.double");
  expect('change implementation("""posts:stamp""")', "posts:stamp", "variable.other.binding",
    "string.quoted.triple");
  expect('expr("posts:stamp")', "posts:stamp", "string.quoted.double", "meta.expression");

  expect("change implementation(stamp)", "stamp", "variable.other.binding", "meta.call.binding");
  expect("change implementation(:stamp)", ":stamp", "variable.other.binding", "meta.call.binding");
  expect(
    "expr(fragment(implementation(\n  boost # configured by the Elixir app\n), points))",
    "boost", "variable.other.binding", "meta.call.binding"
  );
  for (const source of ["expr(boost)", "change implementation(app.stamp)"]) {
    assert(!tokenize(source).tokens.some(token =>
      token.scopes.includes("variable.other.binding.ash-spark")
    ), `Expected no bare binding name in ${source}`);
    checks++;
  }

  expect(temporal, "temporal", "keyword.control.section", "meta.block");
  expect(temporal, "attribute", "variable.parameter.option", "meta.block");
  expect('multitenancy { attribute :"org.id" }', "attribute", "variable.parameter.option", "meta.block");
  expect("attributes { attribute status,\n  string\n}", "attribute", "keyword.declaration", "meta.block");
  expect(temporal, "body", "variable.other.property", "meta.block");
  expect(temporal, "recorded_at", "variable.parameter.option", "meta.block");
  expect(temporal, "now", "support.function", "meta.call");

  expect(publications, "SparkExamples.Workflow.Events", "entity.name.type");
  expect(publications, "pub_sub", "keyword.control.section", "meta.block");
  expect(publications, "signals_in", "keyword.control.section", "meta.block");
  expect(publications, "article_origin", "variable.other.binding", "meta.call.binding");
  expect(publications, "article:preview", "variable.other.binding", "meta.call.binding");
  expect(publications, "article:validate-title", "variable.other.binding", "meta.call.binding");
  expect(publications, "article:publish", "variable.other.binding", "meta.call.binding");
  expect(publications, "article:editorial", "variable.other.binding", "meta.call.binding");
  expect(publications, "pipe_through", "keyword.declaration", "meta.block");
  expect(publications, "publish", "keyword.declaration", "meta.block");
  expect(publications, "publish_all", "keyword.declaration", "meta.block");
  expect(publications, "created", "string.quoted.double", "meta.block");
  expect(publications, "emit", "keyword.declaration", "meta.block");
  expect(publications, "from", "keyword.declaration", "meta.block");
  expect(publications, "on", "keyword.declaration", "meta.block");
  expect("preparations { prepare setup() { on [:read] } }", "on", "variable.parameter.option");
  expect("signals_in { from App.Events { on received, record { action create; argument :payload } } }",
    "argument", "variable.parameter.option", "meta.block");
  expect("pub_sub { publish_all create, [\"events\"] { action :record } }",
    "action", "variable.parameter.option", "meta.block");
  expect("aggregates { count replies, comments { field :id } }", "field", "variable.parameter.option");
  expect("relationships { belongs_to post, App.Post { domain App.Blog } }", "domain",
    "variable.parameter.option");
  expect("reactor App { bulk_create sync, App.Post, create { transaction :batch } }",
    "transaction", "variable.parameter.option");
  expect("reactor App { transaction batch, [App.Post] {} }", "batch", "entity.name.function");
  expect("typed_struct App { typed_struct { field title, string } }", "title", "variable.other.property");
  expect("actions { action preview, string { argument title, string } }", "title", "variable.other.property");
  expect(publications, ":published", "variable.function", "meta.signal.emit");
  expect(publications, ":published", "variable.function", "meta.signal.listener");
  expect(publications, ":record", "entity.name.function", "meta.signal.listener");
  expect(publications, "# Emit the public signal.", "comment.line.number-sign", "meta.signal.emit");
  expect(publications, "# Store the published article.", "comment.line.number-sign", "meta.signal.listener");
  expect('emit App.Signals, # continued\n\n  :"post-created"', ':"post-created"', "variable.function", "meta.signal.emit");
  expect('signals_in { from App.Signals { on published,\n} }\nresource App.Next {}', "App.Next", "entity.name.type");
  expect('emit App.Signals, :"post-created"', ':"post-created"', "variable.function");
  expect('on :"post-created", record', "record", "entity.name.function");

  expect(reactor, "input", "keyword.declaration", "meta.block");
  expect(reactor, "headline", "variable.other.property", "meta.block");
  expect(reactor, "build_payload", "entity.name.function", "meta.block");
  expect(reactor, "publish_preview", "entity.name.function", "meta.block");
  expect(reactor, "verify_payload", "entity.name.function", "meta.block");
  expect(reactor, "run", "variable.parameter.option", "meta.block");
  expect(reactor, "Elixir.Ash.Resource.Actions.Implementation.Builtins.reactor",
    "support.function", "meta.call");
  expect("run reactor(Example.Flow)", "reactor", "support.function", "meta.call");
  expect(reactor, "async?", "variable.parameter.option", "meta.call");
  expect("reactor App.Workflow { bulk_create save_all, App.Post }", "save_all", "entity.name.function");
  expect("reactor App.Workflow { read_one fetch, App.Post }", "fetch", "entity.name.function");
  expect("reactor App.Workflow { change stamp, set_attribute(state, :published) }",
    "stamp", "entity.name.function");
  expect("reactor App.Workflow { load hydrated, result(source), [:author] }",
    "hydrated", "entity.name.function");
  expect(commentLike, "change", "keyword.control", "meta.block");
  expect("reactor App.Workflow { transaction publish, [App.Post] {} }", "publish", "entity.name.function");
  expect(reactor, "repeat_payload", "entity.name.function", "meta.block");
  expect(reactor, "advance", "entity.name.function", "meta.block");
  expect(reactor, "exit_condition", "variable.parameter.option", "meta.block");
  expect(reactor, "counter:finished", "variable.other.binding", "meta.call.binding");
  expect(reactor, "counter:increment", "variable.other.binding", "meta.call.binding");
  expect(reactor, "counter:step", "variable.other.binding", "meta.call.binding");
  expect(reactor, "count", "variable.other.reference", "meta.reactor.template");
  expect(reactor, "build_payload", "variable.other.reference", "meta.reactor.template");
  expect('result(\n  :"published-result", [title])', ':"published-result"', "variable.other.reference");
  expect('element(item, [:name])', "item", "variable.other.reference", "meta.reactor.template");
  expect('element(item, [:name])', ":name", "constant.other.symbol", "meta.list");
  expect("expr(result(score))", "score", "variable.other.property", "meta.expression");
  expect(reactor, "template", "keyword.declaration", "meta.block");
  expect(reactor, "formatted_title", "entity.name.function", "meta.block");
  expect(reactor, "template", "variable.parameter.option", "meta.block");
  expect(reactor, "<%= @headline %>", "string.quoted.double", "meta.block");
  expect(reactor, "published", "entity.name.function", "meta.block");
  expect(reactor, "input", "support.function", "meta.call");
  expect(reactor, "result", "support.function", "meta.call");

  expect(policyFields, "bypass", "keyword.control", "meta.block");
  expect("policies { policy { authorize_if always() } }", "policy", "keyword.control", "meta.block");
  expect("policies {\n policy # no condition\n { authorize_if always() }\n}", "policy", "keyword.control", "meta.block");
  expect(policyFields, "suspended?", "variable.other.property", "meta.call");
  expect(policyFields, "Suspended actors cannot use this domain", "string.quoted.double", "meta.block");
  expect(policyFields, "policy_group", "keyword.control", "meta.block");
  expect("read list { pagination keyset?: true }", "pagination", "keyword.control.section", "meta.block");
  expect("read list { pagination keyset? : true }", "pagination", "keyword.control.section", "meta.block");
  const inlineSections = 'resource App.Entry do\n  ets private?: true\n  resource description: "Entry" do end\nend';
  expect(inlineSections, "ets", "keyword.control.section", "meta.block");
  expect(inlineSections, "resource", "keyword.control.section", "meta.block");
  expect(inlineSections, "private?", "variable.parameter.option", "meta.block");
  expect(inlineSections, "description", "variable.parameter.option", "meta.block");
  expect(policyFields, "keyset?", "variable.parameter.option", "meta.block");
  expect(policyFields, "default_limit", "variable.parameter.option", "meta.block");
  expect(policyFields, "max_page_size", "variable.parameter.option", "meta.block");
  expect(policyFields, ":by_default", "constant.other.symbol", "meta.block");
  expect(policyFields, "field_policy_bypass", "keyword.control", "meta.block");
  expect(policyFields, "actor_attribute_equals", "support.function", "meta.call");
  expect(policyFields, "Ash.Resource.Preparation.Builtins.build", "support.function", "meta.call");
  expect(policyFields, "Ash.Resource.Calculation.Builtins.concat", "support.function", "meta.call");
  expect("validate negate Validate.absent :status", "Validate.absent", "support.function", "meta.call");
  expect("change set_attribute :status, arg :next_status", "arg", "support.function", "meta.call");
  expect("change set_attribute(:status, arg :next_status)", "arg", "support.function", "meta.call");
  expect("expr(visible? and approved?)", "visible?", "variable.other.property", "meta.expression");
  expect("validate present :title # needs a title", "present", "support.function", "meta.call");
  expect("validate present(:title), where: Validate.present :summary", "Validate.present",
    "support.function", "meta.call");
  expect("validate present(:title), where: Validate.present :summary", "where",
    "variable.parameter.option");
  expect("change Change.set_new_attribute :status, :draft do\n  where present :summary\nend",
    "present", "support.function", "meta.call");
  expect("validate present :title # needs a title", "# needs a title", "comment.line.number-sign");
  expect("policy action_type :read do\nend", "do", "keyword.control.elixir", "keyword.control.block.begin");

  expect(interfaces, "SparkExamples.Interface.BlogInterfaces", "entity.name.type");
  expect(interfaces, "SparkExamples.Interface.BlogInterfaces", "support.type", "meta.list");
  expect(interfaces, "publish", "entity.name.function", "meta.block");
  expect(interfaces, "render", "entity.name.function", "meta.block");
  expect(interfaces, "action", "variable.parameter.option", "meta.interface.definition");
  expect(interfaces, "create", "variable.function", "meta.interface.definition");
  expect(interfaces, "calculation", "variable.parameter.option", "meta.interface.definition");
  expect(interfaces, "headline", "variable.function", "meta.block");
  expect(interfaces, ":headline", "variable.function", "meta.interface.definition");
  expect(interfaces, "Formatting", "support.type", "meta.interface.definition");
  expect(interfaces, "# Continue the definition.", "comment.line.number-sign", "meta.interface.definition");
  const mixedInterface = `code_interface {
  define :"read-post", args: [%{title: "literal brace }"}],
    get?: # Continue after the option separator.
      true { action :"read-by-id" }
  define plain
}
resource App.Next {}`;
  expect(mixedInterface, "title", "variable.parameter.option", "meta.map");
  expect(mixedInterface, "true", "constant.language", "meta.interface.definition");
  expect(mixedInterface, ':"read-by-id"', "variable.function", "meta.interface.definition");
  expect(mixedInterface, "plain", "entity.name.function", "meta.interface.definition");
  expect(mixedInterface, "App.Next", "entity.name.type");
  expect("code_interface { define read_post get?: true { action read } }",
    "read", "variable.function", "meta.interface.definition");
  assert.equal(tokenize(mixedInterface).ruleStack.depth, 1);
  checks++;
  expect('code_interface { define :"read-post" { action :"read-by-id" } }',
    ':"read-by-id"', "variable.function", "meta.interface.definition");
  expect("code_interface { define no_target }\nresource App.Next {}", "App.Next", "entity.name.type");
  expect("code_interface { define no_target\n}\nresource App.Next {}", "App.Next", "entity.name.type");
  expect("actions { action publish, :boolean {} }", "publish", "entity.name.function", "meta.block");
  expect(interfaces, "# Call the default create action.", "comment.line.number-sign", "meta.block");
  expect(literals, "expr", "support.function", "meta.call");
  expect("define read_post, action:\r\n  :\"read-post\"", ':"read-post"', "variable.function");

  const continuedCalculation = "calculations {\n calculate fixed, integer, calculation: # expression follows\n\n  expr(42)\n}";
  expect(continuedCalculation, "expr", "support.function", "meta.call");
  expect(continuedCalculation, "42", "constant.numeric", "meta.call");
  const groupedConditional = "expr(cond([do: (false -> 1; true -> 2)]))";
  expect(groupedConditional, "cond", "keyword.control.conditional");
  expect(groupedConditional, "->", "keyword.operator");
  const conditional = `expr(cond do
    score >= 10 -> "high"
    true -> if(score > 1) do
      "middle"
    else
      "low"
    end
  end)`;
  expect(conditional, "cond", "keyword.control.conditional", "meta.conditional");
  expect(conditional, "->", "keyword.operator", "meta.conditional");
  expect(conditional, "else", "keyword.control.conditional", "meta.conditional");
  expect(conditional, "end", "keyword.control.elixir", "meta.conditional");
  expect(conditional, "score", "variable.other.property", "meta.conditional");
  assert.equal(tokenize(conditional).ruleStack.depth, 1);
  checks++;
  const wrappedConditional = `expr(cond # branch list follows
    do
      true -> if(score > 1) # block follows the condition
      do
        score + 1
      else
        0
      end
    end)
  resource App.Next do end`;
  expect(wrappedConditional, "cond", "keyword.control.conditional", "meta.conditional");
  expect(wrappedConditional, "# block follows the condition", "comment.line.number-sign", "meta.conditional");
  expect(wrappedConditional, "else", "keyword.control.conditional", "meta.conditional");
  expect(wrappedConditional, "end", "keyword.control.elixir", "meta.conditional");
  expect(wrappedConditional, "App.Next", "entity.name.type");
  expect('expr(if(active?, do: "yes", else: "no"))', "do", "variable.parameter.option", "meta.call");
  expect("expr(if(active?) do 1)\nresource App.Next do end", "App.Next", "entity.name.type");
  assert.equal(tokenize(wrappedConditional).ruleStack.depth, 1);
  checks++;
  expect("code_interface { define no_target, action:\n}\nresource App.Next {}", "App.Next", "entity.name.type");
  expect(interfaces, "namespace", "variable.parameter.option", "meta.block");
  expect('define read_post, action: :"read-post"', ':"read-post"', "variable.function");

  expect(tenants, "multitenancy", "keyword.control.section", "meta.block");
  expect(tenants, "strategy", "variable.parameter.option", "meta.block");
  expect(tenants, "attribute", "constant.language", "meta.block");
  expect(tenants, "parse_attribute", "variable.parameter.option", "meta.block");
  expect(tenants, "tenant:parse-organization", "variable.other.binding", "meta.call.binding");
  expect(tenants, "tenant_from_attribute", "variable.parameter.option", "meta.block");
  expect(tags, "SparkExamples.OrderedTags.PostTag", "support.type", "meta.expression");
  expect(tags, "post_id", "variable.other.property", "meta.expression");
  expect(tenants, "Ash.SparkFile.MultitenancyTest", "support.type", "meta.tuple");
  expect('temporal { strategy :context }', ':context', "constant.language", "meta.block");

  expect(externalDomain, "external", "keyword.control", "meta.block");
  expect(externalDomain, "use_options", "keyword.control.section", "meta.block");
  expect(externalDomain, "SparkExamples.Declarations.External", "support.type", "meta.block");
  expect("resource App.Post { domain none }", "none", "constant.language", "meta.block");
  expect("resource App.Post do dsl do domain nil end end", "nil", "constant.language", "meta.block");
  expect("resource App.Post do dsl do storage :ets end end", ":ets", "constant.language", "meta.block");
  expect("resource App.Post { use_options { domain nil } }", "nil", "constant.language", "meta.block");

  expect(tags, "replace_tags", "entity.name.function", "meta.block");
  expect(tags, "manage_relationship", "support.function", "meta.call");
  expect(tags, "use_identities", "variable.parameter.option", "meta.call");
  expect(tags, "unique_label", "variable.other.property", "meta.block");
  expect(tags, "through", "variable.parameter.option", "meta.block");
  expect(tags, "first_post_tags", "variable.other.property", "meta.relationship.path");
  expect(tags, "post_tags", "variable.other.property", "meta.relationship.path");
  expect(tags, "tag", "variable.other.property", "meta.relationship.path");
  expect(tags, "SparkExamples.OrderedTags.PostTag", "support.type", "meta.block");
  expect(tags, "manual", "variable.parameter.option", "meta.block");
  expect(tags, "posts:priority-tags", "variable.other.binding", "meta.call.binding");
  expect(tags, "posts:first-two-tags", "variable.other.binding", "meta.call.binding");
  expect(tags, "max_position", "variable.parameter.option", "meta.list");
  expect(tags, "priority_post_tags", "variable.other.property", "meta.block");
  expect(tags, "priority_post_tags", "variable.other.property", "meta.relationship.path");
  expect(tags, "where", "support.function.expression", "meta.call");
  expect(tags, "or_where", "support.function.expression", "meta.call");
  expect(tags, "calc", "support.function.expression", "meta.call");
  expect(tags, "parent", "support.function", "meta.call");
  expect(tags, "position", "variable.other.property", "meta.call");
  expect(extensionFragments, "SparkExamples.FragmentRanking.DomainSettings", "entity.name.type");
  expect(extensionFragments, "SparkExamples", "entity.name.type", "meta.module.path");
  expect(extensionFragments, "FragmentRanking", "entity.name.type", "meta.module.path");
  expect(extensionFragments, "Post", "entity.name.type", "meta.module.path");
  expect(extensionFragments, "FragmentRanking", "support.type", "meta.module.path");
  expect(extensionFragments, "# Use the domain declared above.", "comment.line.number-sign", "meta.module.path");
  expect(extensionFragments, "# Keep the declaration name together.", "comment.line.number-sign", "meta.module.path");
  expect(extensionFragments, "ResourceSettings", "support.type", "meta.list");
  expect(extensionFragments, "ResourceSettings", "entity.name.type", "meta.module.path");
  expect(extensionFragments, "resource", "storage.type.fragment", "meta.module.path");
  expect("expr(MyApp.\r\n  Constants)\nresource App.Next {}", "Constants", "support.type", "meta.module.path");
  expect("expr(MyApp.\n)\nresource App.Next {}", "App.Next", "entity.name.type");
  expect(extensionFragments, "domain", "storage.type.fragment");
  expect(extensionFragments, "resource", "storage.type.fragment");
  expect(extensionFragments, "ranking", "entity.name.section", "meta.block");
  expect(extensionFragments, "threshold", "variable.parameter.option", "meta.block");

  expect(inheritedExtensions, "SparkExamples.FragmentInheritance.ExternalRanking", "entity.name.type");
  expect(inheritedExtensions, "ranking_labels", "entity.name.section", "meta.block");
  expect(inheritedExtensions, "featured", "variable.parameter.option", "meta.block");
  expect(inheritedExtensions, "Ash.SparkFile.DeclarationsTest.ExternalRankingFragment", "support.type", "meta.list");

  expect(namedTypes, "SparkExamples.Types.Status", "entity.name.type");
  expect(namedTypes, "SparkExamples.Types.Status", "support.type", "meta.tuple");
  expect(namedTypes, "awaiting review", "string.quoted.double", "meta.list");
  expect(namedTypes, "Legacy status", "string.quoted.double", "meta.tuple");
  expect(namedTypes, "label", "variable.parameter.option", "meta.list");
  expect(namedTypes, "SparkExamples.Types.Title", "entity.name.type");
  expect(namedTypes, "values", "variable.parameter.option");
  expect(namedTypes, "subtype_of", "variable.parameter.option");
  expect(namedTypes, "constraints", "variable.parameter.option", "meta.block");

  expect(simpleStorage, "storage", "keyword.control", "meta.block");
  expect(simpleStorage, "simple", "constant.language", "meta.block");
  expect(simpleStorage, "data_layer", "variable.parameter.option", "meta.block");
  expect(simpleStorage, "example-data-layer", "variable.other.binding", "meta.call.binding");

  expect(patchedAttributes, "external_key", "keyword.declaration", "meta.block");
  expect(patchedAttributes, "source_id", "variable.other.property", "meta.block");
  expect(patchedAttributes, "external_id", "variable.other.property", "meta.block");

  for (const fixture of [
    commentLike, graphql, literals, embeddedTypes, recursiveTypes, namedTypes, simpleStorage, patchedAttributes, temporal, reactor, publications, policyFields, interfaces, tenants, externalDomain, tags, extensionFragments, inheritedExtensions,
  ]) {
    assert.equal(tokenize(fixture).ruleStack.depth, 1, "Expected fixture to finish at the root scope");
    checks++;
  }

  if (schemaFile) {
    const probes = JSON.parse(fs.readFileSync(schemaFile, "utf8"));
    const failures = [];
    for (const {label, source, line, text, scopes} of probes) {
      const {tokens, ruleStack} = tokenize(source);
      const matches = tokens.some(token =>
        token.line === line && token.text === text && scopes.includes(token.scopes.at(-1))
      );
      if (!matches) {
        const declaration = source.split("\n")[line].trim();
        failures.push(`${label}: expected ${JSON.stringify(text)} in ${scopes.join(" or ")} for ${declaration}`);
      } else if (ruleStack.depth !== 1) {
        failures.push(`${label}: did not return to the root scope`);
      }
    }
    assert.equal(failures.length, 0, failures.join("\n"));
    checks += probes.length;
  }

  console.log(`Spark syntax highlighting passed (${checks} scope checks).`);
}

main().catch(error => {
  console.error(error.message);
  process.exitCode = 1;
});
