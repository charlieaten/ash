const {execFile} = require("node:child_process");
const {existsSync, readdirSync} = require("node:fs");
const fs = require("node:fs/promises");
const os = require("node:os");
const path = require("node:path");
const {fileURLToPath} = require("node:url");
const {promisify} = require("node:util");
const {connect} = require("./lsp-transport.cjs");
const {lineBounds} = require("./editor-core.cjs");
const {hoverToken, quotedLiteralAt} = require("./block-edit.cjs");
const {manifestName, projectServer} = require("./project-lsp.cjs");

const run = promisify(execFile);
const documents = new Map();
const projects = new Map();
const backends = new Map();
const completions = new Map();
let shutdown = false;
let defaultMixPath = "mix";

function projectRoot(file) {
  let directory = path.dirname(file);
  for (;;) {
    if (existsSync(path.join(directory, manifestName)) || existsSync(path.join(directory, "mix.exs"))) return directory;
    const parent = path.dirname(directory);
    if (parent === directory) return undefined;
    directory = parent;
  }
}

function backendFor(root) {
  if (!existsSync(path.join(root, manifestName))) return undefined;
  if (backends.has(root)) return backends.get(root);

  try {
    const backend = projectServer(root, message => {
      if (shutdown) return;
      if (message.method === "textDocument/publishDiagnostics") {
        const {uri, version} = message.params;
        const document = documents.get(uri);
        if (document?.backend !== backend || (version != null && version !== document.version)) return;
      }
      send(message);
    });
    backends.set(root, backend);
    return backend;
  } catch (error) {
    send({method: "window/logMessage", params: {type: 1, message: error.message}});
    return null;
  }
}

async function completeFromBackend(id, backend, params) {
  const controller = new AbortController();
  completions.set(id, controller);
  try {
    const result = await backend.complete(params, controller.signal);
    if (!shutdown) send({id, result});
  } catch (error) {
    if (!shutdown) {
      send({method: "window/logMessage", params: {type: 1, message: error.message}});
      send({id, result: []});
    }
  } finally {
    completions.delete(id);
  }
}

function publish(uri, diagnostics, version) {
  send({method: "textDocument/publishDiagnostics", params: {uri, diagnostics, version}});
}

function schedule(root) {
  if (!projects.has(root)) projects.set(root, {revision: 0});
  const project = projects.get(root);
  project.revision += 1;
  if (project.controller) return;
  clearTimeout(project.timeout);
  project.timeout = setTimeout(() => check(root, project), 300);
}

async function runMix(executable, root, args, signal, extraEnv = {}) {
  function execute(env) {
    const execution = run(executable, args, {cwd: root, env, signal, timeout: 60000});
    execution.child.stdin?.end();
    return execution;
  }

  try {
    await execute({...process.env, ...extraEnv});
  } catch (error) {
    const archives = path.join(os.homedir(), ".mix", "archives");
    const missingHex = [error.stdout, error.stderr].some(output =>
      output?.includes("Mix requires the Hex package manager"));
    if (!missingHex || process.env.MIX_ARCHIVES === archives ||
        !existsSync(archives) || !readdirSync(archives).some(name => name.startsWith("hex-"))) {
      throw error;
    }

    await execute({...process.env, ...extraEnv, MIX_ARCHIVES: archives});
  }
}

async function check(root, project) {
  const revision = project.revision;
  const open = [...documents].filter(([, document]) => document.root === root);
  if (!open.length || shutdown) return;
  const [[, {mixPath}]] = open;

  project.controller = new AbortController();
  let directory;
  try {
    directory = await fs.mkdtemp(path.join(os.tmpdir(), "ash-spark-lsp-"));
    const result = path.join(directory, "diagnostics.json");
    const catalogPath = path.join(directory, "expression-catalog.json");
    const input = path.join(directory, "buffers.json");
    const buffers = Object.fromEntries(open.map(([, {file, text}]) => [file, text]));
    await fs.writeFile(input, JSON.stringify(buffers));
    await runMix(mixPath, root, ["ash.spark.diagnostics", "--input", input, "--output", result],
      project.controller.signal, {ASH_SPARK_EXPRESSION_CATALOG: catalogPath});
    const catalog = existsSync(catalogPath) ? JSON.parse(await fs.readFile(catalogPath, "utf8")) : null;
    const diagnostics = JSON.parse(await fs.readFile(result, "utf8"));
    project.failed = false;

    if (revision === project.revision && !shutdown) {
      // Incomplete edits can temporarily prevent Ash from building the catalog.
      // The completion task checks the buffer's layer before using this snapshot.
      if (catalog !== null) project.expressionCatalog = catalog;
      for (const [uri, {file, text, version}] of open) {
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
        }), version);
      }
    }
  } catch (error) {
    if (revision === project.revision && !shutdown) {
      for (const [uri, {version}] of open) {
        if (documents.has(uri)) publish(uri, [], version);
      }
      const detail = error.stderr?.trim() || error.message;
      send({method: "window/logMessage", params: {type: 1, message: detail}});
      if (!project.failed) {
        project.failed = true;
        send({method: "window/showMessage", params: {type: 2, message: "Ash Spark could not run compiler diagnostics."}});
      }
    }
  } finally {
    if (directory) await fs.rm(directory, {recursive: true, force: true});
    project.controller = undefined;
    if (revision !== project.revision && !shutdown) schedule(root);
  }
}

async function hover(id, params) {
  const document = documents.get(params.textDocument.uri);
  if (!document) return send({id, result: null});

  if (document.backend) {
    const controller = new AbortController();
    completions.set(id, controller);
    try {
      const result = await document.backend.hover(params, controller.signal);
      if (!shutdown && !controller.signal.aborted) send({id, result});
    } catch (error) {
      if (!shutdown && !controller.signal.aborted) {
        send({method: "window/logMessage", params: {type: 1, message: error.message}});
        send({id, result: null});
      }
    } finally {
      completions.delete(id);
    }
    return;
  }

  const {line, character} = params.position;
  const bounds = lineBounds(document.text, line);
  if (!bounds || character >= bounds[1] - bounds[0]) return send({id, result: null});

  const [offset] = bounds;
  const token = hoverToken(document.text, offset + character);
  if (!token) return send({id, result: null});

  const range = {
    start: {line, character: token.start - offset},
    end: {line, character: token.end - offset}
  };
  return complete(id, {...params, position: range.end, context: undefined}, {token, range});
}

function hoverResult(suggestions, {token, range}) {
  const matches = suggestions.filter(item => item.label === token.name);
  const suggestion = (token.call && matches.find(item => item.kind === 3)) || matches[0];
  if (!suggestion) return null;

  const signature = suggestion.detail ||
    (suggestion.kind === 3 && suggestion.insertText.startsWith(token.name + "(") ?
      token.name + "(…)" : token.name);
  const contents = [{language: "ash-spark", value: signature}];
  const documentation = suggestion.documentation?.value ?? suggestion.documentation;
  if (documentation) contents.push(documentation);
  return {contents, range};
}

async function complete(id, params, hoverContext) {
  const document = documents.get(params.textDocument.uri);
  if (!document) {
    send({id, result: []});
    return;
  }

  if (document.backend) return completeFromBackend(id, document.backend, params);

  const {line, character} = params.position;
  const bounds = lineBounds(document.text, line);
  if (!bounds) {
    send({id, result: []});
    return;
  }

  const [lineStart, lineEnd] = bounds;
  const lineText = document.text.slice(lineStart, lineEnd);
  const before = lineText.slice(0, character);
  const trigger = params.context?.triggerCharacter;
  if ((trigger === "(" && !/[\p{L}\p{Nl}_][\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}]*[?!]?[ \t]*\($/u.test(before)) ||
      (trigger === "{" && !before.endsWith("%{")) ||
      (trigger === "." && !before.includes('"') && !/[\p{L}\p{Nl}_][\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}]*[?!]?\.$/u.test(before))) {
    send({id, result: []});
    return;
  }

  const precedingLines = document.text.slice(0, lineStart);
  const quotedName = /(?:^|[^\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}.])(?:implementation|(?:[A-Z][A-Za-z_0-9]*\.)*arg)[ \t]*\(\s*:?"((?:\\[^\r\n]|[^"\\\r\n])*)$/u.exec(precedingLines + before);
  const literal = !quotedName && !hoverContext && before.includes('"') &&
    quotedLiteralAt(document.text, precedingLines.length + character);
  const literalPartial = literal ? before.slice(literal.start - precedingLines.length) : null;
  const relativePath = !quotedName && !literal && /(?<![\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}.!?:])__MODULE__(?:\.[A-Z][A-Za-z_0-9]*)*\.[A-Za-z_0-9]*$/u.exec(before);
  const partial = quotedName?.[1] ?? literalPartial ?? relativePath?.[0] ??
    /(?<![\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}.!?])(?:[A-Z][A-Za-z_0-9]*\.)+[A-Za-z_0-9]*$|(?<![\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}?!"]):[\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}?!]*$|[\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}?!]*$/u.exec(before)[0];
  const symbolPrefix = !quotedName && partial.startsWith(":") ? ":" : "";
  const prefix = precedingLines + before.slice(0, character - partial.length) +
    (relativePath ? "__MODULE__." : symbolPrefix);
  const argumentSymbol = !literal && symbolPrefix &&
    /(?:^|[^\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}.])(?:[A-Z][A-Za-z_0-9]*\.)*arg[ \t]*\(\s*:$/u.test(prefix);
  const remainder = lineText.slice(character);
  const quotedSuffix = quotedName && /^(?:\\[^\r\n]|[^"\\\r\n])*(?=")/.exec(remainder);
  const wordSuffix = relativePath || /^[A-Z]/.test(partial || remainder) ?
    /^[A-Za-z_0-9]*(?:\.[A-Za-z_0-9]+)*/ : /^[\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}?!]*/u;
  const suffix = literal ?
    remainder.slice(0, literal.end - precedingLines.length - character) :
    quotedSuffix?.[0] ?? (quotedName ?
      /^(?:\\[^\r\n]|[^"\\)\]}\r\n])*/.exec(remainder)[0] : wordSuffix.exec(remainder)[0]);
  const following = remainder.slice(suffix.length);
  const range = {
    start: {line, character: character - partial.length},
    end: {line, character: character + suffix.length}
  };
  const controller = new AbortController();
  completions.set(id, controller);
  let directory;

  try {
    directory = await fs.mkdtemp(path.join(os.tmpdir(), "ash-spark-complete-"));
    const input = path.join(directory, "prefix.spark");
    const output = path.join(directory, "items.json");
    const buffersFile = path.join(directory, "buffers.json");
    const buffers = Object.fromEntries([...documents.values()]
      .filter(open => open.root === document.root)
      .map(open => [open.file, open.text]));
    await Promise.all([fs.writeFile(input, prefix), fs.writeFile(buffersFile, JSON.stringify(buffers))]);
    const cursorEnd = Buffer.byteLength(precedingLines + before + suffix);
    const args = ["ash.spark.complete", "--input", input, "--output", output, "--buffers", buffersFile];
    if (hoverContext) args.push("--hover", hoverContext.token.name);
    const catalog = projects.get(document.root)?.expressionCatalog;
    const position = Buffer.byteLength(precedingLines + before);
    const completionEnv = {
      ASH_SPARK_COMPLETION_CURSOR: JSON.stringify({file: document.file, end: cursorEnd, position}),
      ASH_SPARK_FUNCTION_HOVER: hoverContext?.token.call ? "1" : "0"
    };
    if (catalog) {
      const catalogPath = path.join(directory, "expression-catalog.json");
      await fs.writeFile(catalogPath, JSON.stringify(catalog));
      completionEnv.ASH_SPARK_EXPRESSION_CATALOG = catalogPath;
    }
    await runMix(document.mixPath, document.root, args, controller.signal, completionEnv);
    const suggestions = JSON.parse(await fs.readFile(output, "utf8"));
    if (controller.signal.aborted || shutdown) return;
    if (hoverContext) return send({id, result: hoverResult(suggestions, hoverContext)});
    const candidates = literal ? suggestions.filter(item =>
      item.textEdit || (item.kind === 12 && item.insertText?.startsWith(literal.symbol ? ":" : '"'))
    ) : suggestions;
    send({id, result: candidates.map(item => {
      if (item.textEdit) return item;
      const {insertText} = item;
      if (item.kind === 3 && insertText.startsWith(item.label + "(") && /^[ \t]*\(/.test(following)) {
        return {...item, insertText: item.label, insertTextFormat: 1, textEdit: {range, newText: item.label}};
      }

      const separator = following.startsWith(":") && insertText.endsWith(": ") ? 2 :
        /^[ \t(]/.test(following) && insertText.endsWith(" ") && !insertText.endsWith(": ") ? 1 : 0;

      let newText = insertText.slice(0, insertText.length - separator);
      if (quotedName && (item.kind === 18 || item.kind === 6)) {
        newText = insertText + (quotedSuffix ? "" : '"');
      } else if (argumentSymbol && item.kind === 6) {
        const bareSymbol = /^[\p{Ll}\p{Lo}\p{Lm}\p{Nl}_][\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}]*[?!]?$/u;
        newText = ":" + (bareSymbol.test(item.label) ? insertText : JSON.stringify(item.label));
      }

      if (literal?.symbol && !newText.startsWith(':"')) {
        const filterText = ":" + JSON.stringify(newText.slice(1));
        return {...item, filterText, textEdit: {range, newText}};
      }

      return {...item, textEdit: {range, newText}};
    })});
  } catch (error) {
    if (!controller.signal.aborted) {
      send({method: "window/logMessage", params: {type: 1, message: error.stderr?.trim() || error.message}});
    }
    if (!shutdown && !controller.signal.aborted) send({id, result: hoverContext ? null : []});
  } finally {
    completions.delete(id);
    if (directory) await fs.rm(directory, {recursive: true, force: true});
  }
}

function receive({id, method, params}) {
  switch (method) {
    case "initialize":
      defaultMixPath = params?.initializationOptions?.mixPath || "mix";
      send({id, result: {capabilities: {
        textDocumentSync: {openClose: true, change: 1, save: {includeText: true}},
        hoverProvider: true,
        completionProvider: {triggerCharacters: [",", ":", "(", ".", "[", "{", '"']}
      }}});
      break;
    case "textDocument/didOpen": {
      const {uri, text, version} = params.textDocument;
      if (!uri.startsWith("file:")) break;
      const file = fileURLToPath(uri);
      if (path.extname(file) !== ".spark") break;
      const root = projectRoot(file);
      if (!root) break;
      const backend = backendFor(root);
      if (backend === null) break;
      const mixPath = params.ashSparkMixPath || defaultMixPath;
      documents.set(uri, {file, root, text, version, backend, mixPath});
      if (backend) backend.notify(method, {textDocument: params.textDocument});
      else schedule(root);
      break;
    }
    case "textDocument/didChange":
    case "textDocument/didSave": {
      const {uri} = params.textDocument;
      const document = documents.get(uri);
      if (!document) break;
      const text = method === "textDocument/didChange" ? params.contentChanges.at(-1)?.text : params.text;
      if (typeof text === "string") {
        const version = params.textDocument.version ?? document.version;
        documents.set(uri, {...document, text, version});
      }
      if (document.backend) document.backend.notify(method, params, document.text);
      else schedule(document.root);
      break;
    }
    case "textDocument/didClose": {
      const {uri} = params.textDocument;
      const document = documents.get(uri);
      documents.delete(uri);
      if (document) publish(uri, [], document.version);
      if (document?.backend) document.backend.notify(method, params);
      else if (document) schedule(document.root);
      break;
    }
    case "textDocument/completion":
      complete(id, params);
      break;
    case "textDocument/hover":
      hover(id, params);
      break;
    case "$/cancelRequest":
      completions.get(params.id)?.abort();
      break;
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
  for (const controller of completions.values()) controller.abort();
  for (const backend of backends.values()) backend.stop();
  for (const project of projects.values()) {
    clearTimeout(project.timeout);
    project.controller?.abort();
  }
}

process.stdin.on("end", stop);
const send = connect(process.stdin, process.stdout, receive);
