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
  project.timeout = setTimeout(() => check(root, project), 300);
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
    const input = path.join(directory, "buffers.json");
    const buffers = Object.fromEntries(open.map(([, {file, text}]) => [file, text]));
    await fs.writeFile(input, JSON.stringify(buffers));
    await run(mix, ["ash.spark.diagnostics", "--input", input, "--output", result], {
      cwd: root,
      signal: project.controller.signal
    });
    const diagnostics = JSON.parse(await fs.readFile(result, "utf8"));

    if (revision === project.revision && !shutdown) {
      for (const [uri, {file, text}] of open) {
        if (!documents.has(uri)) continue;
        const lines = text.split(/\r\n|\n|\r/);
        publish(uri, diagnostics.filter(item => item.file === file).map(item => {
          const line = Math.min(lines.length - 1, Math.max(0, (item.line || 1) - 1));
          const entry = /^(\s*)(\S*)/.exec(lines[line]);
          const character = item.column ?? entry[1].length;
          const end = item.end_column ?? character + entry[2].length;
          return {
            range: {start: {line, character}, end: {line, character: end}},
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
      send({id, result: {capabilities: {textDocumentSync: {openClose: true, change: 1, save: {includeText: true}}}}});
      break;
    case "textDocument/didOpen": {
      const {uri, text} = params.textDocument;
      if (!uri.startsWith("file:")) break;
      const file = fileURLToPath(uri);
      if (path.extname(file) !== ".spark") break;
      const root = projectRoot(file);
      if (!root) break;
      documents.set(uri, {file, root, text});
      schedule(root);
      break;
    }
    case "textDocument/didChange":
    case "textDocument/didSave": {
      const {uri} = params.textDocument;
      const document = documents.get(uri);
      if (!document) break;
      const text = method === "textDocument/didChange" ? params.contentChanges.at(-1)?.text : params.text;
      if (typeof text === "string") documents.set(uri, {...document, text});
      schedule(document.root);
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
