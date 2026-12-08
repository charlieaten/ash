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

module.exports = {rustBlockPlanner, rustContentLength};
