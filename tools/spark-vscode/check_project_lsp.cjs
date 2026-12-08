const assert = require("node:assert/strict");
const {spawn} = require("node:child_process");
const {PassThrough} = require("node:stream");
const fs = require("node:fs/promises");
const os = require("node:os");
const path = require("node:path");
const {test} = require("node:test");
const {setTimeout: delay} = require("node:timers/promises");
const {pathToFileURL} = require("node:url");
const extension = path.resolve(process.env.SPARK_EDITOR_PACKAGE || __dirname);
const transport = path.join(extension, "lsp-transport.cjs");
const {connect} = require(transport);
const {lineBounds, documentEnd, compilerOffsets, completionTrim, diagnosticRanges, rustFrameDecoder, rustFrameEncoder} = require(path.join(extension, "editor-core.cjs"));

test("LSP document positions use UTF-16 across mixed newlines", () => {
  const text = "🧭\r\na\r\nb\r🧭\n";
  assert.deepEqual([0, 1, 2, 3, 4, 5].map(line => lineBounds(text, line)),
    [[0, 2], [4, 5], [7, 8], [9, 11], [12, 12], undefined]);
  assert.deepEqual(documentEnd(text.slice(0, -1)), {line: 3, character: 2});
  assert.deepEqual(documentEnd(text), {line: 4, character: 0});
  assert.deepEqual(documentEnd(""), {line: 0, character: 0});
});

test("Ash completion preserves Unicode offsets and existing delimiters", () => {
  const text = "ä🧭\r\n  reference";
  for (let cursor = 0; cursor <= text.length; cursor++) {
    for (let end = cursor; end <= text.length; end++) {
      assert.deepEqual(compilerOffsets(text, cursor, end), [
        Buffer.byteLength(text.slice(0, cursor)), Buffer.byteLength(text.slice(0, end))
      ]);
    }
  }
  assert.equal(completionTrim("public?: ", ": false", false), 2);
  assert.equal(completionTrim("public?: ", " false", false), 0);
  assert.equal(completionTrim("allow_nil? ", " false", false), 1);
  assert.equal(completionTrim("increment(${1})", " \t(:version)", true), -1);
  assert.equal(completionTrim("increment(${1})", " \n(:version)", true), 0);
});

test("compiler diagnostic spans use editor columns and stay inside the buffer", () => {
  const source = "untouched\r\n  🧭 field\r";
  assert.deepEqual(diagnosticRanges(source, [
    {line: 2},
    {line: 2, column: 5, end_column: 10},
    {line: 2, column: 50, end_column: 90},
    {line: 99}
  ]), [
    {start: {line: 1, character: 2}, end: {line: 1, character: 4}},
    {start: {line: 1, character: 5}, end: {line: 1, character: 10}},
    {start: {line: 1, character: 10}, end: {line: 1, character: 10}},
    {start: {line: 2, character: 0}, end: {line: 2, character: 0}}
  ]);
});

test("LSP frames survive arbitrary chunk boundaries and multibyte JSON", () => {
  if (process.env.SPARK_EDITOR_PACKAGE &&
      require("node:fs").existsSync(path.join(extension, "spark-editor-core.wasm"))) {
    assert.equal(typeof rustFrameDecoder, "function");
    assert.equal(typeof rustFrameEncoder, "function");
  }

  const stream = new PassThrough();
  const messages = [];
  const errors = [];
  const outgoing = [];
  const send = connect(stream, {write: frame => outgoing.push(frame)},
    message => messages.push(message), error => errors.push(error));

  send({id: 1, result: "🧭"});
  send({id: 2, result: null});
  for (const [index, result] of ["🧭", null].entries()) {
    const body = JSON.stringify({jsonrpc: "2.0", id: index + 1, result});
    assert.equal(outgoing[index].toString(), `Content-Length: ${Buffer.byteLength(body)}\r\n\r\n${body}`);
  }

  const body = Buffer.from(JSON.stringify({ok: "🧭"}));
  const header = Buffer.from("Content-Type: application/vscode-jsonrpc\r\ncOnTeNt-LeNgTh:\t" +
    body.length + " \r\n\r\n");
  for (const byte of Buffer.concat([header, body])) stream.write(Buffer.from([byte]));

  const sameFrame = Buffer.concat([header, body]);
  stream.write(Buffer.concat([sameFrame, sameFrame]));
  assert.deepEqual(messages, [{ok: "🧭"}, {ok: "🧭"}, {ok: "🧭"}]);
  assert.deepEqual(errors, []);
  stream.write("Content-Length: 2147483648\r\n\r\n");
  assert.equal(errors.length, 1);
  assert.match(errors[0].message, /invalid LSP Content-Length/);
});

function hostMain() {
  const assert = require("node:assert/strict");
  const {pathToFileURL} = require("node:url");
  const {connect} = require(process.argv[2]);
  const rootUri = pathToFileURL(process.cwd()).href;
  let opened;
  const send = connect(process.stdin, process.stdout, ({id, method, params}) => {
    switch (method) {
      case "initialize":
        assert.equal(params.rootUri, rootUri);
        assert.deepEqual(params.capabilities.general.positionEncodings, ["utf-16"]);
        assert.equal(params.capabilities.textDocument.publishDiagnostics.versionSupport, true);
        send({id, result: {capabilities: {
          textDocumentSync: {openClose: true, change: 2},
          completionProvider: {},
          hoverProvider: true
        }}});
        break;
      case "textDocument/didOpen":
        opened = params.textDocument;
        assert.equal(opened.languageId, "widget-spark");
        assert.equal(opened.text, "widget\r\nprefix\r  wrong 🧭");
        send({method: "textDocument/publishDiagnostics", params: {
          uri: opened.uri,
          diagnostics: [{range: {start: {line: 2, character: 2}, end: {line: 2, character: 7}},
            severity: 1, source: "Widget", message: "Unknown widget option"}]
        }});
        break;
      case "textDocument/completion":
        assert.equal(params.textDocument.uri, opened.uri);
        assert.deepEqual(params.position, {line: 2, character: 2});
        send({id, result: {isIncomplete: false, items: [{label: "color", insertText: "color "}]}});
        break;
      case "textDocument/hover":
        assert.equal(params.textDocument.uri, opened.uri);
        send({id, result: {contents: {kind: "markdown", value: "**Widget option**"}}});
        break;
      case "textDocument/didChange":
        assert.equal(params.textDocument.version, 2);
        assert.deepEqual(params.contentChanges, [{
          range: {start: {line: 0, character: 0}, end: {line: 2, character: 10}},
          text: "widget 🧭\n  color blue"
        }]);
        send({method: "textDocument/publishDiagnostics", params: {
          uri: opened.uri, version: 1, diagnostics: [{message: "Stale widget warning"}]
        }});
        send({method: "textDocument/publishDiagnostics", params: {
          uri: opened.uri, version: 2, diagnostics: []
        }});
        break;
    }
  });
}

function sparkClient(t) {
  const server = spawn(process.execPath, [path.join(extension, "lsp-server.cjs")], {stdio: ["pipe", "pipe", "pipe"]});
  const exited = new Promise(resolve => server.on("exit", resolve));
  const stderr = [];
  server.stderr.on("data", chunk => stderr.push(chunk.toString("utf8")));
  const inbox = [];
  const waiting = [];
  const send = connect(server.stdout, server.stdin, message => {
    const index = waiting.findIndex(({matches}) => matches(message));
    if (index < 0) inbox.push(message);
    else waiting.splice(index, 1)[0].resolve(message);
  });

  async function receive(matches) {
    const index = inbox.findIndex(matches);
    if (index >= 0) return inbox.splice(index, 1)[0];
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error(JSON.stringify({inbox, stderr}))), 2000);
      waiting.push({matches, resolve: message => {
        clearTimeout(timer);
        resolve(message);
      }});
    });
  }

  t.after(async () => {
    server.kill();
    await exited;
  });

  const response = id => receive(message => message.id === id);
  const diagnostics = () => receive(message => message.method === "textDocument/publishDiagnostics");

  return {send, response, diagnostics, exited, inbox};
}

test("a Spark project supplies its own standard LSP backend", {timeout: 10000}, async t => {
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), "spark-project-lsp-"));
  const project = path.join(await fs.realpath(directory), "widget");
  await fs.mkdir(project);
  await fs.writeFile(path.join(directory, "mix.exs"), "");
  await fs.writeFile(path.join(project, "host.cjs"), "(" + hostMain.toString() + ")();\n");
  await fs.writeFile(path.join(project, "spark-lsp.json"), JSON.stringify({
    command: process.execPath,
    args: ["host.cjs", transport],
    languageId: "widget-spark"
  }));

  const uri = pathToFileURL(path.join(project, "example.spark")).href;
  t.after(() => fs.rm(directory, {recursive: true, force: true}));
  const {send, response, diagnostics, exited, inbox} = sparkClient(t);

  send({id: 1, method: "initialize", params: {capabilities: {}}});
  assert((await response(1)).result.capabilities.completionProvider);

  send({method: "textDocument/didOpen", params: {
    textDocument: {uri, languageId: "ash-spark", version: 1, text: "widget\r\nprefix\r  wrong 🧭"}
  }});
  send({id: 3, method: "textDocument/completion", params: {
    textDocument: {uri}, position: {line: 2, character: 2}
  }});

  const first = (await diagnostics()).params;
  assert.equal(first.uri, uri);
  assert.equal(first.version, undefined);
  assert.equal(first.diagnostics[0].message, "Unknown widget option");
  assert.equal(first.diagnostics[0].source, "Widget");
  assert.deepEqual(first.diagnostics[0].range, {start: {line: 2, character: 2}, end: {line: 2, character: 7}});
  assert.deepEqual((await response(3)).result.items, [{label: "color", insertText: "color "}]);

  send({id: 9, method: "textDocument/hover", params: {
    textDocument: {uri}, position: {line: 2, character: 3}
  }});
  assert.deepEqual((await response(9)).result.contents, {kind: "markdown", value: "**Widget option**"});

  send({method: "textDocument/didChange", params: {
    textDocument: {uri, version: 2}, contentChanges: [{text: "widget 🧭\n  color blue"}]
  }});
  assert.deepEqual((await diagnostics()).params, {uri, version: 2, diagnostics: []});

  send({id: 2, method: "shutdown"});
  await response(2);
  send({method: "exit"});
  assert.equal(await exited, 0);
  assert(!inbox.some(message => message.method === "window/logMessage"), JSON.stringify(inbox));
});

test("Ash reports diagnostics only for the version it checked", {timeout: 10000}, async t => {
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), "ash-spark-versions-"));
  const project = await fs.realpath(directory);
  t.after(() => fs.rm(directory, {recursive: true, force: true}));

  await fs.writeFile(path.join(project, "mix.exs"), "");
  await fs.writeFile(path.join(project, "ash.spark.diagnostics"), "(" + fakeMix.toString() + ")();");
  const uri = pathToFileURL(path.join(project, "example.spark")).href;
  const {send, response, diagnostics, exited, inbox} = sparkClient(t);
  const open = (version, text) => send({method: "textDocument/didOpen", params: {
    textDocument: {uri, languageId: "ash-spark", version, text},
    ashSparkMixPath: process.execPath
  }});
  const change = (version, text) => send({method: "textDocument/didChange", params: {
    textDocument: {uri, version}, contentChanges: [{text}]
  }});

  send({id: 1, method: "initialize", params: {capabilities: {}}});
  await response(1);
  open(1, "first");
  const first = (await diagnostics()).params;
  assert.equal(first.version, 1);
  assert.equal(first.diagnostics[0].message, "first");

  change(2, "slow");
  const deadline = Date.now() + 3000;
  while (!(await fs.stat(path.join(project, "started")).catch(() => null))) {
    assert(Date.now() < deadline, "the slow check should start");
    await delay(40);
  }

  change(3, "latest");
  send({id: 10, method: "test/barrier"});
  assert.equal((await response(10)).error.code, -32601);
  await fs.writeFile(path.join(project, "release"), "");
  const latest = (await diagnostics()).params;
  assert.equal(latest.version, 3);
  assert.equal(latest.diagnostics[0].message, "latest");

  send({method: "textDocument/didClose", params: {textDocument: {uri}}});
  assert.deepEqual((await diagnostics()).params, {uri, version: 3, diagnostics: []});
  open(4, "reopened");
  const reopened = (await diagnostics()).params;
  assert.equal(reopened.version, 4);
  assert.equal(reopened.diagnostics[0].message, "reopened");

  send({id: 2, method: "shutdown"});
  await response(2);
  send({method: "exit"});
  assert.equal(await exited, 0);
  assert(!inbox.some(message => message.method === "window/logMessage"), JSON.stringify(inbox));
});

async function fakeMix() {
  const fs = require("node:fs/promises");
  const {setTimeout: delay} = require("node:timers/promises");
  const input = process.argv[process.argv.indexOf("--input") + 1];
  const output = process.argv[process.argv.indexOf("--output") + 1];
  const [[file, text]] = Object.entries(JSON.parse(await fs.readFile(input, "utf8")));
  if (text === "slow") {
    await fs.writeFile("started", "");
    const deadline = Date.now() + 4000;
    while (!(await fs.stat("release").catch(() => null))) {
      if (Date.now() >= deadline) throw new Error("The test did not release the slow check");
      await delay(10);
    }
  }
  await fs.writeFile(output, JSON.stringify([{file, message: text, severity: "warning", line: 1}]));
}
