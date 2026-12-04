const {execFile} = require("node:child_process");
const {existsSync} = require("node:fs");
const fs = require("node:fs/promises");
const os = require("node:os");
const path = require("node:path");
const {fileURLToPath} = require("node:url");
const {promisify} = require("node:util");
const {connect} = require("./lsp-transport.cjs");

const run = promisify(execFile);
const documents = new Map();
const projects = new Map();
let shutdown = false;
let mix = "mix";

function projectRoot(file) {
  let directory = path.dirname(file);
  for (;;) {
    if (existsSync(path.join(directory, "mix.exs"))) return directory;
    const parent = path.dirname(directory);
    if (parent === directory) return undefined;
    directory = parent;
  }
}

function publish(uri, diagnostics) {
  send({method: "textDocument/publishDiagnostics", params: {uri, diagnostics}});
}

function schedule(root) {
  if (!projects.has(root)) projects.set(root, {revision: 0});
  const project = projects.get(root);
  project.revision += 1;
  if (project.controller) return;
  clearTimeout(project.timeout);
  project.timeout = setTimeout(() => check(root, project), 150);
}

async function check(root, project) {
  const revision = project.revision;
  const open = [...documents].filter(([, document]) => document.root === root);
  if (!open.length || shutdown) return;

  project.controller = new AbortController();
  let directory;
  try {
    directory = await fs.mkdtemp(path.join(os.tmpdir(), "ash-spark-lsp-"));
    const result = path.join(directory, "diagnostics.json");
    const paths = open.map(([, document]) => document.file);
    await run(mix, ["ash.spark.diagnostics", "--output", result, ...paths], {cwd: root, signal: project.controller.signal});
    const diagnostics = JSON.parse(await fs.readFile(result, "utf8"));

    if (revision === project.revision && !shutdown) {
      for (const [uri, {file}] of open) {
        if (!documents.has(uri)) continue;
        publish(uri, diagnostics.filter(item => item.file === file).map(item => {
          const line = Math.max(0, (item.line || 1) - 1);
          return {
            range: {start: {line, character: 0}, end: {line, character: 1}},
            severity: item.severity === "warning" ? 2 : 1,
            source: "Ash Spark",
            message: item.message
          };
        }));
      }
    }
  } catch (error) {
    if (revision === project.revision && !shutdown) {
      for (const [uri] of open) {
        if (documents.has(uri)) publish(uri, []);
      }
      const detail = error.stderr?.trim() || error.message;
      send({method: "window/logMessage", params: {type: 1, message: detail}});
    }
  } finally {
    if (directory) await fs.rm(directory, {recursive: true, force: true});
    project.controller = undefined;
    if (revision !== project.revision && !shutdown) schedule(root);
  }
}

function receive({id, method, params}) {
  switch (method) {
    case "initialize":
      mix = params?.initializationOptions?.mixPath || "mix";
      send({id, result: {capabilities: {textDocumentSync: {openClose: true, change: 0, save: true}}}});
      break;
    case "textDocument/didOpen": {
      const {uri} = params.textDocument;
      if (!uri.startsWith("file:")) break;
      const file = fileURLToPath(uri);
      if (path.extname(file) !== ".spark") break;
      const root = projectRoot(file);
      if (!root) break;
      documents.set(uri, {file, root});
      schedule(root);
      break;
    }
    case "textDocument/didSave": {
      const document = documents.get(params.textDocument.uri);
      if (document) schedule(document.root);
      break;
    }
    case "textDocument/didClose": {
      const {uri} = params.textDocument;
      const document = documents.get(uri);
      documents.delete(uri);
      publish(uri, []);
      if (document) schedule(document.root);
      break;
    }
    case "shutdown":
      stop();
      send({id, result: null});
      break;
    case "exit":
      process.exit(shutdown ? 0 : 1);
      break;
    default:
      if (id !== undefined) send({id, error: {code: -32601, message: "Method not found"}});
  }
}

function stop() {
  shutdown = true;
  for (const project of projects.values()) {
    clearTimeout(project.timeout);
    project.controller?.abort();
  }
}

process.stdin.on("end", stop);
const send = connect(process.stdin, process.stdout, receive);
