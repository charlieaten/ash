const assert = require("node:assert/strict");
const {spawn} = require("node:child_process");
const fs = require("node:fs/promises");
const os = require("node:os");
const path = require("node:path");
const {test} = require("node:test");
const {pathToFileURL} = require("node:url");
const {connect} = require("./lsp-transport.cjs");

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
        send({id, result: {capabilities: {
          textDocumentSync: {openClose: true, change: 2},
          completionProvider: {},
          hoverProvider: true
        }}});
        break;
      case "textDocument/didOpen":
        opened = params.textDocument;
        assert.equal(opened.languageId, "widget-spark");
        assert.equal(opened.text, "widget 🧭\n  wrong");
        send({method: "textDocument/publishDiagnostics", params: {
          uri: opened.uri,
          diagnostics: [{range: {start: {line: 1, character: 2}, end: {line: 1, character: 7}},
            severity: 1, source: "Widget", message: "Unknown widget option"}]
        }});
        break;
      case "textDocument/completion":
        assert.equal(params.textDocument.uri, opened.uri);
        assert.deepEqual(params.position, {line: 1, character: 2});
        send({id, result: {isIncomplete: false, items: [{label: "color", insertText: "color "}]}});
        break;
      case "textDocument/hover":
        assert.equal(params.textDocument.uri, opened.uri);
        send({id, result: {contents: {kind: "markdown", value: "**Widget option**"}}});
        break;
      case "textDocument/didChange":
        assert.equal(params.textDocument.version, 2);
        assert.deepEqual(params.contentChanges, [{
          range: {start: {line: 0, character: 0}, end: {line: 1, character: 7}},
          text: "widget 🧭\n  color blue"
        }]);
        send({method: "textDocument/publishDiagnostics", params: {uri: opened.uri, diagnostics: []}});
        break;
    }
  });
}

test("a Spark project supplies its own standard LSP backend", {timeout: 10000}, async t => {
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), "spark-project-lsp-"));
  const project = path.join(await fs.realpath(directory), "widget");
  await fs.mkdir(project);
  await fs.writeFile(path.join(directory, "mix.exs"), "");
  await fs.writeFile(path.join(project, "host.cjs"), "(" + hostMain.toString() + ")();\n");
  await fs.writeFile(path.join(project, "spark-lsp.json"), JSON.stringify({
    command: process.execPath,
    args: ["host.cjs", require.resolve("./lsp-transport.cjs")],
    languageId: "widget-spark"
  }));

  const uri = pathToFileURL(path.join(project, "example.spark")).href;
  const server = spawn(process.execPath, [require.resolve("./lsp-server.cjs")], {stdio: ["pipe", "pipe", "pipe"]});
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
    await fs.rm(directory, {recursive: true, force: true});
  });

  const response = id => receive(message => message.id === id);
  const diagnostics = () => receive(message => message.method === "textDocument/publishDiagnostics");

  send({id: 1, method: "initialize", params: {capabilities: {}}});
  assert((await response(1)).result.capabilities.completionProvider);

  send({method: "textDocument/didOpen", params: {
    textDocument: {uri, languageId: "ash-spark", version: 1, text: "widget 🧭\n  wrong"}
  }});
  send({id: 3, method: "textDocument/completion", params: {
    textDocument: {uri}, position: {line: 1, character: 2}
  }});

  const first = (await diagnostics()).params;
  assert.equal(first.uri, uri);
  assert.equal(first.diagnostics[0].message, "Unknown widget option");
  assert.equal(first.diagnostics[0].source, "Widget");
  assert.deepEqual((await response(3)).result.items, [{label: "color", insertText: "color "}]);

  send({id: 9, method: "textDocument/hover", params: {
    textDocument: {uri}, position: {line: 1, character: 3}
  }});
  assert.deepEqual((await response(9)).result.contents, {kind: "markdown", value: "**Widget option**"});

  send({method: "textDocument/didChange", params: {
    textDocument: {uri, version: 2}, contentChanges: [{text: "widget 🧭\n  color blue"}]
  }});
  assert.deepEqual((await diagnostics()).params.diagnostics, []);

  send({id: 2, method: "shutdown"});
  await response(2);
  send({method: "exit"});
  assert.equal(await exited, 0);
  assert(!inbox.some(message => message.method === "window/logMessage"), JSON.stringify(inbox));
});
