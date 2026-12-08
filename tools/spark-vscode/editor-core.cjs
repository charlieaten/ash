// SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
//
// SPDX-License-Identifier: MIT

const {readFileSync} = require("node:fs");
const path = require("node:path");

let activeBlock;

function loadRustCore() {
  try {
    const binary = readFileSync(path.join(__dirname, "spark-editor-core.wasm"));
    return new WebAssembly.Instance(new WebAssembly.Module(binary), {
      editor: {
        next_keyword() { return activeBlock.keywords.next().value ?? 0; },
        closing_matches_indentation(offset) { return activeBlock.matchesIndentation(offset); },
        next_line_is_indented() { return activeBlock.hasIndentedBody(); }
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

const rustFrameDecoder = typeof rust?.lsp_decoder_new === "function" ?
  function createDecoder() {
    let handle = rust.lsp_decoder_new();
    return {
      append(chunk) {
        const address = rust.lsp_decoder_append(handle, chunk.length) >>> 0;
        Buffer.from(rust.memory.buffer, address, chunk.length).set(chunk);
      },
      next() {
        const payload = rust.lsp_decoder_next(handle);
        if (payload === -1n) return undefined;
        if (payload === -2n) throw new Error("Missing or invalid LSP Content-Length header");
        const address = Number(payload >> 32n) >>> 0;
        const length = Number(payload & 0xffffffffn);
        return Buffer.from(rust.memory.buffer, address, length).toString("utf8");
      },
      close() {
        if (handle) rust.lsp_decoder_drop(handle);
        handle = 0;
      }
    };
  } : undefined;

const rustFrameEncoder = typeof rust?.lsp_frame_prepare === "function" ?
  function encode(payload) {
    const bodyLength = Buffer.byteLength(payload, "utf8");
    const frame = rust.lsp_frame_prepare(bodyLength);
    const address = Number(frame >> 32n) >>> 0;
    const length = Number(frame & 0xffffffffn);
    const bytes = Buffer.from(rust.memory.buffer, address, length);
    bytes.write(payload, length - bodyLength, bodyLength, "utf8");

    // A queued stream write must own its bytes before the next frame reuses the buffer.
    return Buffer.from(bytes);
  } : undefined;

function withDocument(text, lookup) {
  const address = rust.document_buffer(text.length);
  Buffer.from(rust.memory.buffer, address, text.length * 2).write(text, "utf16le");

  return lookup();
}

function documentPosition(text, lookup) {
  const pair = withDocument(text, lookup);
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

function compilerOffsets(text, cursor, end) {
  if (typeof rust?.document_utf8_offsets === "function") {
    return documentPosition(text.slice(0, end), () => rust.document_utf8_offsets(cursor, end));
  }
  return [Buffer.byteLength(text.slice(0, cursor)), Buffer.byteLength(text.slice(0, end))];
}

function completionTrim(insertText, following, callSnippet) {
  if (typeof rust?.completion_trim === "function") {
    return withDocument(insertText + following, () => rust.completion_trim(insertText.length, callSnippet));
  }
  if (callSnippet && /^[ \t]*\(/.test(following)) return -1;
  if (insertText.endsWith(": ")) return following.startsWith(":") ? 2 : 0;
  return insertText.endsWith(" ") && /^[ \t(]/.test(following) ? 1 : 0;
}

function diagnosticRanges(text, diagnostics) {
  if (diagnostics.length === 0) return [];

  function collect(lastLine, columns) {
    return diagnostics.map(({line, column, end_column}) => {
      line = Math.min(lastLine, Math.max(0, (line || 1) - 1));
      const [start, end] = columns(line, column, end_column);
      return {start: {line, character: start}, end: {line, character: end}};
    });
  }

  if (typeof rust?.document_diagnostic_columns === "function") {
    return withDocument(text, () => {
      const lastLine = Number(rust.document_end() >> 32n);
      return collect(lastLine, (line, column, end) => {
        const range = rust.document_diagnostic_columns(line, column ?? -1, end ?? -1);
        return [Number(range >> 32n), Number(range & 0xffffffffn)];
      });
    });
  }

  const lines = text.split(/\r\n|\n|\r/);
  return collect(lines.length - 1, (line, column, end) => {
    const source = lines[line];
    const [, indentation, token] = /^(\s*)(\S*)/.exec(source);
    const start = Math.min(column ?? indentation.length, source.length);
    return [start, Math.min(Math.max(start, end ?? start + token.length), source.length)];
  });
}

module.exports = {rustBlockPlanner, rustFrameDecoder, rustFrameEncoder, lineBounds, documentEnd, compilerOffsets, completionTrim, diagnosticRanges};
