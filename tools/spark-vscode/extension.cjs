const path = require("node:path");
const {fork} = require("node:child_process");
const vscode = require("vscode");
const {connect} = require("./lsp-transport.cjs");
const {blockEnd} = require("./block-edit.cjs");

function activate(context) {
  context.subscriptions.push(
    vscode.commands.registerCommand("ashSpark.insertBlockEnd", insertBlockEnd),
    vscode.window.onDidChangeActiveTextEditor(updateBlockContext),
    vscode.window.onDidChangeTextEditorSelection(updateBlockContext),
    vscode.workspace.onDidChangeTextDocument(({document}) => {
      if (document === vscode.window.activeTextEditor?.document) updateBlockContext();
    })
  );
  updateBlockContext();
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
    const requests = new Map();
    const documentVersions = new Map();
    // Keep versions distinct when the same URI is closed and reopened.
    let nextDocumentVersion = 1;
    let nextRequest = 3;
    const send = connect(server.stdout, server.stdin, message => {
      if (message.id === 1) {
        send({method: "initialized", params: {}});
        context.subscriptions.push(
          vscode.languages.registerCompletionItemProvider({language: "ash-spark", scheme: "file"}, {
            provideCompletionItems(document, position, token, completionContext) {
              return request("textDocument/completion", document, position, token, {
                context: {
                  triggerKind: completionContext.triggerKind + 1,
                  triggerCharacter: completionContext.triggerCharacter
                }
              }).then(completionItems);
            }
          }, ",", ":", "(", ".", "[", "{", '"'),
          vscode.languages.registerHoverProvider({language: "ash-spark", scheme: "file"}, {
            async provideHover(document, position, token) {
              const result = await request("textDocument/hover", document, position, token);
              if (!result) return;
              const contents = Array.isArray(result.contents) ? result.contents : [result.contents];
              const markdown = contents.map(content => {
                if (typeof content === "string") return new vscode.MarkdownString(content);
                if (content.language) return new vscode.MarkdownString().appendCodeblock(content.value, content.language);
                if (content.kind === "plaintext") return new vscode.MarkdownString().appendText(content.value);
                return new vscode.MarkdownString(content.value);
              });
              return new vscode.Hover(markdown, editorRange(result.range));
            }
          }),
          vscode.workspace.onDidOpenTextDocument(document => open(document)),
          vscode.workspace.onDidChangeTextDocument(({document, contentChanges}) => {
            if (contentChanges.length) {
              notify("didChange", document, {}, {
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
      } else if (requests.has(message.id)) {
        const {resolve, cancelled} = requests.get(message.id);
        requests.delete(message.id);
        cancelled.dispose();
        resolve(message.result);
      } else if (message.method === "textDocument/publishDiagnostics") {
        const {uri, version, diagnostics: items} = message.params;
        const currentVersion = documentVersions.get(uri);
        if (currentVersion === undefined || (version != null && version !== currentVersion)) return;
        diagnostics.set(vscode.Uri.parse(uri), items.map(item => {
          const {start, end} = item.range;
          const diagnostic = new vscode.Diagnostic(
            new vscode.Range(start.line, start.character, end.line, end.character),
            item.message,
            item.severity >= 1 && item.severity <= 4 ? item.severity - 1 : vscode.DiagnosticSeverity.Error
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

    function request(method, document, position, token, params) {
      if (!server.connected || token.isCancellationRequested) return Promise.resolve(undefined);

      return new Promise(resolve => {
        const id = nextRequest++;
        const cancelled = token.onCancellationRequested(() => {
          if (server.connected) send({method: "$/cancelRequest", params: {id}});
          requests.delete(id);
          cancelled.dispose();
          resolve(undefined);
        });
        requests.set(id, {resolve, cancelled});
        send({id, method, params: {
          textDocument: {uri: document.uri.toString()},
          position: {line: position.line, character: position.character},
          ...params
        }});
      });
    }

    function notify(method, document, fields = {}, params = {}) {
      if (document.languageId !== "ash-spark" || document.uri.scheme !== "file" || !server.connected) return;
      const uri = document.uri.toString();
      if (method === "didOpen" || method === "didChange") {
        fields = {...fields, version: nextDocumentVersion++};
        documentVersions.set(uri, fields.version);
        diagnostics.delete(document.uri);
      } else if (method === "didClose") {
        documentVersions.delete(uri);
        diagnostics.delete(document.uri);
      }
      send({method: `textDocument/${method}`, params: {textDocument: {uri, ...fields}, ...params}});
    }

    function open(document) {
      notify("didOpen", document, {languageId: document.languageId, text: document.getText()}, {
        ashSparkMixPath: vscode.workspace.getConfiguration("ashSpark", document.uri).get("mixPath")
      });
    }

    server.on("exit", () => {
      for (const {resolve, cancelled} of requests.values()) {
        cancelled.dispose();
        resolve(undefined);
      }
      requests.clear();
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
      capabilities: {textDocument: {publishDiagnostics: {versionSupport: true}}},
      initializationOptions: {mixPath: vscode.workspace.getConfiguration("ashSpark").get("mixPath")}
    }});
  }

  context.subscriptions.push(vscode.workspace.onDidGrantWorkspaceTrust(start));
  start();
}

function editorRange(range) {
  if (!range) return;
  const {start, end} = range;
  return new vscode.Range(start.line, start.character, end.line, end.character);
}

function completionItems(result) {
  const items = (Array.isArray(result) ? result : result?.items ?? []).map(item => {
    const completion = new vscode.CompletionItem(item.label, item.kind ? item.kind - 1 : undefined);
    const edit = item.textEdit;
    const range = edit?.range ?? edit?.replace;
    if (range) {
      const {start, end} = range;
      completion.range = new vscode.Range(start.line, start.character, end.line, end.character);
    }
    const insertText = edit?.newText ?? item.insertText;
    if (insertText !== undefined) {
      completion.insertText = item.insertTextFormat === 2 ?
        new vscode.SnippetString(insertText) : insertText;
    }
    completion.detail = item.detail;
    completion.sortText = item.sortText;
    completion.filterText = item.filterText;
    completion.documentation = item.documentation?.kind === "markdown" ?
      new vscode.MarkdownString(item.documentation.value) : item.documentation?.value ?? item.documentation;
    return completion;
  });
  return result?.isIncomplete ? new vscode.CompletionList(items, true) : items;
}

function blockEdit(editor) {
  if (editor?.document.languageId !== "ash-spark" || editor.selections.length !== 1 ||
      !editor.selection.isEmpty) return;

  const {document, selection, options} = editor;
  const before = document.lineAt(selection.active.line).text.slice(0, selection.active.character);
  if (!/(?:^|[ \t])do[ \t]*(?:#.*)?$/.test(before)) return;

  const offset = document.offsetAt(selection.active);
  const unit = options.insertSpaces ? " ".repeat(Number(options.tabSize) || 4) : "\t";
  const newline = document.eol === vscode.EndOfLine.CRLF ? "\r\n" : "\n";
  return blockEnd(document.getText(), offset, unit, newline);
}

function updateBlockContext() {
  vscode.commands.executeCommand("setContext", "ashSpark.canCloseBlock",
    Boolean(blockEdit(vscode.window.activeTextEditor)));
}

async function insertBlockEnd() {
  const editor = vscode.window.activeTextEditor;
  const insertion = blockEdit(editor);
  if (!insertion) {
    await vscode.commands.executeCommand("type", {text: "\n"});
    return;
  }

  const inserted = await editor.edit(builder => builder.insert(editor.selection.active, insertion.text));
  if (inserted) {
    const position = editor.document.positionAt(insertion.cursor);
    editor.selection = new vscode.Selection(position, position);
  }
}

module.exports = {activate};
