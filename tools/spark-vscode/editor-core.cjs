// SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
//
// SPDX-License-Identifier: MIT

const {readFileSync} = require("node:fs");
const path = require("node:path");

let activeBlock;
let activeHeader;

function loadRustCore() {
  try {
    const binary = readFileSync(path.join(__dirname, "spark-editor-core.wasm"));
    return new WebAssembly.Instance(new WebAssembly.Module(binary), {
      editor: {
        next_keyword() { return activeBlock.keywords.next().value ?? 0; },
        closing_matches_indentation(offset) { return activeBlock.matchesIndentation(offset); },
        next_line_is_indented() { return activeBlock.hasIndentedBody(); },
        header_byte(offset) { return activeHeader[offset]; }
      }
    }).exports;
  } catch {
    return;
  }
}

const rust = loadRustCore();

const rustBlockPlanner = typeof rust?.insert_block_end === "function" ?
  function plan(opener, keywords, matchesIndentation, hasIndentedBody) {
    activeBlock = {keywords, matchesIndentation, hasIndentedBody};
    try {
      return Boolean(rust.insert_block_end(opener));
    } finally {
      activeBlock = undefined;
    }
  } : undefined;

const rustContentLength = typeof rust?.lsp_content_length === "function" ?
  function contentLength(headers) {
    activeHeader = headers;
    try {
      const length = rust.lsp_content_length(headers.length);
      return length < 0 ? undefined : length;
    } finally {
      activeHeader = undefined;
    }
  } : undefined;

function documentPosition(text, lookup) {
  const address = rust.document_buffer(text.length);
  Buffer.from(rust.memory.buffer, address, text.length * 2).write(text, "utf16le");

  const pair = lookup();
  if (pair !== -1n) return [Number(pair >> 32n), Number(pair & 0xffffffffn)];
}

const hasRustPositions = typeof rust?.document_buffer === "function";

function lineBounds(text, line) {
  if (hasRustPositions) return documentPosition(text, () => rust.document_line(line));
  const lines = text.split(/(\r\n|\n|\r)/);
  const value = lines[line * 2];
  if (value === undefined) return undefined;
  const start = lines.slice(0, line * 2).join("").length;
  return [start, start + value.length];
}

function documentEnd(text) {
  if (hasRustPositions) {
    const [line, character] = documentPosition(text, rust.document_end);
    return {line, character};
  }
  const lines = text.split(/\r\n|\n|\r/);
  return {line: lines.length - 1, character: lines.at(-1).length};
}

module.exports = {rustBlockPlanner, rustContentLength, lineBounds, documentEnd};
