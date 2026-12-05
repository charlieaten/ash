const literalStart = /(?<![\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}?!])f"|%"[^\r\n]*|"""|'{3}|"|'|~[irRwWsScCDTNU](?:"""|'{3}|[\/"'|(\[{<])/u;
const character = /(?<![\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}])\?(?:\\[^\r]|[^\\\r]|\\(?![\s\S]))/u;
const comment = /#[^\r\n]*/;
const blockKeyword = /(?<![\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}.:@])(do|end)(?![\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}.?!:])/;
const blockTokens = new RegExp([literalStart.source, character.source, comment.source, blockKeyword.source].join("|"), "gu");
const expressionTokens = new RegExp([literalStart.source, character.source, comment.source, "[\\s\\S]"].join("|"), "yu");
const sigilClosers = {"(": ")", "[": "]", "{": "}", "<": ">"};

function blockEnd(text, offset, unit, newline) {
  const start = lineStart(text, offset);
  const before = text.slice(start, offset);
  const opener = /(?:^|[ \t])(do)[ \t]*(?:#[^\r\n]*)?$/.exec(before);
  const following = text.slice(offset);
  const [suffix, ...lines] = following.split(/\r\n|\n|\r/);

  if (!opener || !/^[ \t)\]}]*$/.test(suffix)) return;

  const openerOffset = start + opener.index + opener[0].indexOf("do");
  const indentation = leadingWhitespace(before);
  let depth = 0;
  let found = false;

  const scan = new RegExp(blockTokens);
  let token;
  while ((token = scan.exec(text))) {
    if (token[0] === 'f"') {
      scan.lastIndex = skipTemplate(text, scan.lastIndex);
    } else {
      scan.lastIndex = skipLiteral(text, token[0], scan.lastIndex);
    }
    if (token.index < openerOffset) continue;
    if (!found) {
      if (token.index !== openerOffset || token[1] !== "do") return;
      found = true;
    }

    if (token[1] === "do") depth += 1;
    if (token[1] === "end" && --depth === 0) {
      const endIndentation = leadingWhitespace(text.slice(lineStart(text, token.index), token.index));
      if (endIndentation.startsWith(indentation)) return;
      break;
    }
  }

  if (!found) return;
  const nextContent = lines.find(line => line.trim());
  if (nextContent) {
    const nextIndentation = leadingWhitespace(nextContent);
    if (nextIndentation.startsWith(indentation) && nextIndentation.length > indentation.length) return;
  }

  const body = newline + indentation + unit;
  return {text: body + newline + indentation + "end", cursor: offset + body.length};
}

// The quotation marks and braces in interpolated expressions belong to the template.
function skipTemplate(text, offset) {
  const parts = /\\[^\r\n]|#\{|[^"\\#\r\n]+|#|"|(?=\r|\n)/y;
  const expression = new RegExp(expressionTokens);
  const stack = ["template"];

  while (stack.length && offset < text.length) {
    const withinString = stack.at(-1) === "template";
    const scanner = withinString ? parts : expression;
    scanner.lastIndex = offset;
    const match = scanner.exec(text);
    if (!match || match[0] === "") return offset;
    const [part] = match;
    offset = scanner.lastIndex;

    if (withinString) {
      if (part === '"') stack.pop();
      if (part === "#{") stack.push("brace");
    } else {
      if (part === "}") stack.pop();
      if (part === "{") stack.push("brace");
      if (part === 'f"') stack.push("template");
      else offset = skipLiteral(text, part, offset);
    }
  }

  return offset;
}

// Return the next offset after a literal. An unfinished multiline literal runs to EOF.
function skipLiteral(text, opener, offset) {
  if (opener === '"""') {
    const lineBreak = /[ \t]*\r?\n/y;
    lineBreak.lastIndex = offset;
    if (lineBreak.test(text)) {
      const closing = /^[ \t]*"""/gm;
      closing.lastIndex = lineBreak.lastIndex;
      return closing.exec(text) ? closing.lastIndex : text.length;
    }

    const end = text.indexOf(opener, offset);
    return end === -1 ? text.length : end + opener.length;
  }

  if (opener === '"') return skipQuoted(text, offset, '"', true);
  if (opener === "'") return skipQuoted(text, offset, "'", true);
  if (opener === "'''") {
    const closing = /^[ \t]*'{3}/gm;
    closing.lastIndex = offset;
    return closing.exec(text) ? closing.lastIndex : text.length;
  }
  if (!opener.startsWith("~") || opener.length < 3) return offset;

  const delimiter = opener.slice(2);
  if (delimiter.length === 3) {
    const closing = new RegExp("^[ \\t]*" + delimiter + "[A-Za-z0-9]*", "gm");
    closing.lastIndex = offset;
    return closing.exec(text) ? closing.lastIndex : text.length;
  }

  const closer = sigilClosers[delimiter] ?? delimiter;
  const end = skipQuoted(text, offset, closer, true);
  const modifiers = /[A-Za-z0-9]*/y;
  modifiers.lastIndex = end;
  modifiers.exec(text);
  return modifiers.lastIndex;
}

function skipQuoted(text, offset, closer, multiline) {
  for (let index = offset; index < text.length; index++) {
    const character = text[index];
    if (!multiline && (character === "\r" || character === "\n")) return index;
    if (character === closer) return index + 1;
    if (character === "\\") {
      const next = text[index + 1];
      if (!multiline && (next === "\r" || next === "\n")) return index + 1;
      index++;
    }
  }

  return text.length;
}

function lineStart(text, offset) {
  if (offset === 0) return 0;
  return Math.max(text.lastIndexOf("\n", offset - 1), text.lastIndexOf("\r", offset - 1)) + 1;
}

function leadingWhitespace(text) {
  return /^[ \t]*/.exec(text)[0];
}

module.exports = {blockEnd};
