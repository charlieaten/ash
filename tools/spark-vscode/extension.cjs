const path = require("node:path");
const {fork} = require("node:child_process");
const vscode = require("vscode");
const {connect} = require("./lsp-transport.cjs");

function activate(context) {
  let started = false;
  function start() {
    if (started || !vscode.workspace.isTrusted) return;
    started = true;

    const diagnostics = vscode.languages.createDiagnosticCollection("ash-spark");
    const output = vscode.window.createOutputChannel("Ash Spark");
    const server = fork(path.join(__dirname, "lsp-server.cjs"), [], {
      env: {...process.env, ELECTRON_RUN_AS_NODE: "1"},
      stdio: ["pipe", "pipe", "pipe", "ipc"]
    });
    const completions = new Map();
    let nextRequest = 3;
    const send = connect(server.stdout, server.stdin, message => {
      if (message.id === 1) {
        send({method: "initialized", params: {}});
        context.subscriptions.push(
          vscode.languages.registerCompletionItemProvider({language: "ash-spark", scheme: "file"}, {
            provideCompletionItems(document, position, token) {
              return new Promise(resolve => {
                if (!server.connected || token.isCancellationRequested) {
                  resolve([]);
                  return;
                }

                const id = nextRequest++;
                const cancelled = token.onCancellationRequested(() => {
                  if (server.connected) send({method: "$/cancelRequest", params: {id}});
                  completions.delete(id);
                  cancelled.dispose();
                  resolve([]);
                });
                completions.set(id, {resolve, cancelled});
                send({id, method: "textDocument/completion", params: {
                  textDocument: {uri: document.uri.toString()},
                  position: {line: position.line, character: position.character}
                }});
              });
            }
          }, ","),
          vscode.workspace.onDidOpenTextDocument(document => open(document)),
          vscode.workspace.onDidChangeTextDocument(({document, contentChanges}) => {
            if (contentChanges.length) {
              notify("didChange", document, {version: document.version}, {
                contentChanges: [{text: document.getText()}]
              });
            }
          }),
          vscode.workspace.onDidSaveTextDocument(document => notify("didSave", document, {}, {text: document.getText()})),
          vscode.workspace.onDidCloseTextDocument(document => notify("didClose", document))
        );
        for (const document of vscode.workspace.textDocuments) open(document);
      } else if (message.id === 2) {
        send({method: "exit"});
      } else if (completions.has(message.id)) {
        const {resolve, cancelled} = completions.get(message.id);
        completions.delete(message.id);
        cancelled.dispose();
        resolve((message.result || []).map(item => {
          const completion = new vscode.CompletionItem(item.label, item.kind - 1);
          const {start, end} = item.textEdit.range;
          completion.range = new vscode.Range(start.line, start.character, end.line, end.character);
          completion.insertText = item.insertTextFormat === 2 ?
            new vscode.SnippetString(item.textEdit.newText) : item.textEdit.newText;
          completion.documentation = item.documentation;
          return completion;
        }));
      } else if (message.method === "textDocument/publishDiagnostics") {
        const {uri, diagnostics: items} = message.params;
        diagnostics.set(vscode.Uri.parse(uri), items.map(item => {
          const {start, end} = item.range;
          const diagnostic = new vscode.Diagnostic(
            new vscode.Range(start.line, start.character, end.line, end.character),
            item.message,
            item.severity === 2 ? vscode.DiagnosticSeverity.Warning : vscode.DiagnosticSeverity.Error
          );
          diagnostic.source = item.source;
          return diagnostic;
        }));
      } else if (message.method === "window/logMessage") {
        output.appendLine(message.params.message);
      } else if (message.method === "window/showMessage") {
        vscode.window.showWarningMessage(message.params.message, "Show Output").then(action => {
          if (action === "Show Output") output.show();
        });
      }
    });

    function notify(method, document, fields = {}, params = {}) {
      if (document.languageId !== "ash-spark" || document.uri.scheme !== "file" || !server.connected) return;
      send({method: `textDocument/${method}`, params: {textDocument: {uri: document.uri.toString(), ...fields}, ...params}});
    }

    function open(document) {
      notify("didOpen", document, {languageId: document.languageId, version: document.version, text: document.getText()});
    }

    server.on("exit", () => {
      for (const {resolve, cancelled} of completions.values()) {
        cancelled.dispose();
        resolve([]);
      }
      completions.clear();
    });
    server.on("error", error => output.appendLine(error.message));
    server.stderr.on("data", chunk => output.append(chunk.toString("utf8")));
    server.stdin.on("error", error => output.appendLine(error.message));
    context.subscriptions.push(diagnostics, output, {
      dispose() {
        if (server.connected) send({id: 2, method: "shutdown"});
      }
    });

    send({id: 1, method: "initialize", params: {
      processId: process.pid,
      capabilities: {},
      initializationOptions: {mixPath: vscode.workspace.getConfiguration("ashSpark").get("mixPath")}
    }});
  }

  context.subscriptions.push(vscode.workspace.onDidGrantWorkspaceTrust(start));
  start();
}

module.exports = {activate};
