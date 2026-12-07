const {spawn} = require("node:child_process");
const {readFileSync} = require("node:fs");
const path = require("node:path");
const {pathToFileURL} = require("node:url");
const {connect} = require("./lsp-transport.cjs");

const manifestName = "spark-lsp.json";

function projectServer(root, publish) {
  const manifest = path.join(root, manifestName);
  const configuration = JSON.parse(readFileSync(manifest, "utf8"));
  const {command, args = [], languageId = "spark"} = configuration ?? {};
  if (typeof command !== "string" || !command.trim() ||
      !Array.isArray(args) || !args.every(arg => typeof arg === "string") ||
      typeof languageId !== "string" || !languageId.trim()) {
    throw new Error("Expected a command, optional string arguments, and optional languageId in " + manifest);
  }

  const child = spawn(command, args, {cwd: root, stdio: ["pipe", "pipe", "pipe"]});
  const rootUri = pathToFileURL(root).href;
  const folder = {uri: rootUri, name: path.basename(root)};
  const pending = new Map();
  let nextId = 1;
  let stopped = false;

  const send = connect(child.stdout, child.stdin, message => {
    if (message.method && message.id !== undefined) {
      switch (message.method) {
        case "workspace/configuration":
          send({id: message.id, result: message.params.items.map(() => null)});
          break;
        case "workspace/workspaceFolders":
          send({id: message.id, result: [folder]});
          break;
        default:
          send({id: message.id, error: {code: -32601, message: "Method not found"}});
      }
    } else if (pending.has(message.id)) {
      const {resolve, reject} = pending.get(message.id);
      if (message.error) reject(new Error(message.error.message));
      else resolve(message.result);
    } else if (["textDocument/publishDiagnostics", "window/logMessage", "window/showMessage"].includes(message.method)) {
      publish(message);
    }
  }, error => {
    log(command + ": " + error.message);
    stop(error);
  });

  function request(method, params, signal) {
    const id = nextId++;
    return new Promise((resolve, reject) => {
      if (stopped || signal?.aborted) {
        resolve(null);
        return;
      }

      function finish(callback, value) {
        clearTimeout(timer);
        signal?.removeEventListener("abort", cancel);
        pending.delete(id);
        callback(value);
      }

      function cancel() {
        send({method: "$/cancelRequest", params: {id}});
        finish(resolve, null);
      }

      const timer = setTimeout(() => {
        send({method: "$/cancelRequest", params: {id}});
        finish(reject, new Error(command + " timed out during " + method));
      }, 60000);

      pending.set(id, {resolve: value => finish(resolve, value), reject: error => finish(reject, error)});
      signal?.addEventListener("abort", cancel, {once: true});
      send({id, method, params});
    });
  }

  function log(message) {
    publish({method: "window/logMessage", params: {type: 1, message}});
  }

  function stop(error) {
    if (stopped) return;
    stopped = true;
    child.kill();
    for (const {resolve, reject} of pending.values()) {
      if (error) reject(error);
      else resolve(null);
    }
  }

  child.on("error", error => stop(error));
  child.on("exit", code => {
    if (!stopped) log(command + " exited (" + code + ")");
    stop();
  });
  child.stdin.on("error", error => stop(error));
  child.stderr.on("data", chunk => log(chunk.toString("utf8")));

  const initialized = request("initialize", {
    processId: process.pid,
    rootPath: root,
    rootUri,
    workspaceFolders: [folder],
    capabilities: {
      general: {positionEncodings: ["utf-16"]},
      workspace: {workspaceFolders: true},
      textDocument: {
        completion: {completionItem: {snippetSupport: true}},
        publishDiagnostics: {versionSupport: true}
      }
    }
  }).then(result => {
    if (stopped || !result) return null;
    const capabilities = result.capabilities ?? {};
    if (capabilities.positionEncoding && capabilities.positionEncoding !== "utf-16") {
      throw new Error(command + " selected an unsupported LSP position encoding: " + capabilities.positionEncoding);
    }
    send({method: "initialized", params: {}});
    const sync = capabilities.textDocumentSync;
    return {
      sync: typeof sync === "number" ? {openClose: true, change: sync} : sync ?? {},
      completion: Boolean(capabilities.completionProvider),
      hover: Boolean(capabilities.hoverProvider)
    };
  }).catch(error => {
    log(error.message);
    stop();
    return null;
  });

  function notify(method, params, previousText) {
    initialized.then(state => {
      if (stopped || !state) return;
      const {sync} = state;

      switch (method) {
        case "textDocument/didOpen":
          if (!sync.openClose) return;
          params = {...params, textDocument: {...params.textDocument, languageId}};
          break;
        case "textDocument/didChange":
          if (!sync.change) return;
          if (sync.change === 2 && typeof previousText === "string") {
            const lines = previousText.split(/\r\n|\r|\n/);
            const range = {start: {line: 0, character: 0}, end: {line: lines.length - 1, character: lines.at(-1).length}};
            params = {...params, contentChanges: params.contentChanges.map(change => ({...change, range}))};
          }
          break;
        case "textDocument/didSave":
          if (!sync.save) return;
          if (!sync.save.includeText) params = {textDocument: params.textDocument};
          break;
        case "textDocument/didClose":
          if (!sync.openClose) return;
          break;
      }

      send({method, params});
    });
  }

  return {
    notify,
    async complete(params, signal) {
      if (!(await initialized)?.completion) return [];
      return await request("textDocument/completion", params, signal) ?? [];
    },
    async hover(params, signal) {
      if (!(await initialized)?.hover) return null;
      return await request("textDocument/hover", params, signal) ?? null;
    },
    stop
  };
}

module.exports = {manifestName, projectServer};
