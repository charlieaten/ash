const {rustBlockPlanner} = require("./editor-core.cjs");

const literalStart = /(?<![\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}?!])f"|%"[^\r\n]*|"""|'{3}|"|'|~[irRwWsScCDTNU](?:"""|'{3}|[\/"'|(\[{<])/u;
const character = /(?<![\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}])\?(?:\\[^\r]|[^\\\r]|\\(?![\s\S]))/u;
const comment = /#[^\r\n]*/;
const blockKeyword = /(?<![\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}.:@])(do|end)(?![\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}.?!:])/;
const blockTokens = new RegExp([literalStart.source, character.source, comment.source, blockKeyword.source].join("|"), "gu");
const expressionTokens = new RegExp([literalStart.source, character.source, comment.source, "[\\s\\S]"].join("|"), "yu");
const templateText = {
  formatted: /\\[^\r\n]|#\{|[^"\\#\r\n]+|#|"|(?=\r|\n)/y,
  quoted: /\\[\s\S]|#\{|[^"\\#]+|[\s\S]/y,
  heredoc: /(^[ \t]*""")|\\[\s\S]|#\{|[^\\#\r\n]+|[\s\S]/my,
};
const heredocOpening = /[ \t]*\r?\n/y;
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
  const matchesIndentation = end => {
    const endIndentation = leadingWhitespace(text.slice(lineStart(text, end), end));
    return endIndentation.startsWith(indentation);
  };
  const hasIndentedBody = () => {
    const nextContent = lines.find(line => line.trim());
    if (!nextContent) return false;
    const nextIndentation = leadingWhitespace(nextContent);
    return nextIndentation.startsWith(indentation) && nextIndentation.length > indentation.length;
  };
  const planner = rustBlockPlanner && text.length < 0x7fffffff ? rustBlockPlanner : javascriptBlockPlanner;
  if (!planner(openerOffset, blockKeywords(text, openerOffset), matchesIndentation, hasIndentedBody)) return;

  const body = newline + indentation + unit;
  return {text: body + newline + indentation + "end", cursor: offset + body.length};
}

function* blockKeywords(text, from) {
  const scan = new RegExp(blockTokens);
  let token;
  while ((token = scan.exec(text))) {
    scan.lastIndex = skipString(text, token[0], scan.lastIndex);
    if (token.index >= from && token[1]) {
      yield token[1] === "do" ? token.index + 1 : -token.index - 1;
    }
  }
}

function javascriptBlockPlanner(opener, keywords, matchesIndentation, hasIndentedBody) {
  if (keywords.next().value !== opener + 1) return false;

  let depth = 1;
  for (const token of keywords) {
    if (token > 0) depth++;
    else if (--depth === 0) return !matchesIndentation(-token - 1) && !hasIndentedBody();
  }

  return !hasIndentedBody();
}

function skipString(text, opener, offset) {
  if (opener === 'f"') return skipTemplate(text, "formatted", offset).end;

  const fallback = skipLiteral(text, opener, offset);
  const template = templateOpening(text, opener, offset);
  if (!template) return fallback;

  if (!text.slice(template.offset, fallback).includes("#{")) return fallback;

  const skipped = skipTemplate(text, template.kind, template.offset);
  if (skipped.closed) return skipped.end;

  if (startsInExpression(text, offset - opener.length)) return skipped.end;
  return fallback;
}

function startsInExpression(text, offset) {
  const start = lineStart(text, offset);
  const prefix = text.slice(start, offset);
  if (/\bexpr(?:[ \t]*(?:\(|do:?)|[ \t]+)[^"']*$/.test(prefix)) return true;

  // The direct argument may start on the line after its expression opener.
  if (!prefix.trim() && start > 0) {
    const previousEnd = text[start - 2] === "\r" ? start - 2 : start - 1;
    const previous = text.slice(lineStart(text, previousEnd), previousEnd);
    return /\bexpr(?:[ \t]*\(|[ \t]+do:?)[ \t]*$/.test(previous);
  }

  return false;
}

function templateOpening(text, opener, offset) {
  if (opener === 'f"') return {kind: "formatted", offset};
  if (opener === '"') return {kind: "quoted", offset};
  if (opener === '"""') {
    const opening = new RegExp(heredocOpening);
    opening.lastIndex = offset;
    if (opening.test(text)) return {kind: "heredoc", offset: opening.lastIndex};
  }
}

// Only outer DSL tokens participate in matching a do with its end.
function skipTemplate(text, kind, offset) {
  const scanners = Object.fromEntries(Object.entries(templateText).map(([kind, pattern]) =>
    [kind, new RegExp(pattern)]
  ));
  const expression = new RegExp(expressionTokens);
  const stack = [kind];

  while (stack.length && offset < text.length) {
    const state = stack.at(-1);
    const scanner = state === "brace" ? expression : scanners[state];
    scanner.lastIndex = offset;
    const match = scanner.exec(text);
    if (!match || match[0] === "") break;
    const [part] = match;
    offset = scanner.lastIndex;

    if (state === "brace") {
      if (part === "}") stack.pop();
      else if (part === "{") stack.push("brace");
      else {
        const template = templateOpening(text, part, offset);
        if (template) {
          stack.push(template.kind);
          offset = template.offset;
        } else {
          offset = skipLiteral(text, part, offset);
        }
      }
    } else if (part === "#{") {
      stack.push("brace");
    } else if (state === "heredoc" ? match[1] : part === '"') {
      stack.pop();
    }
  }

  return {end: offset, closed: stack.length === 0};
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

function hoverToken(text, offset) {
  const identifier = /[:@]?[\p{L}\p{Nl}_][\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}]*(?:\.[\p{L}\p{Nl}_][\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}]*)*[?!]?/u;
  const quoted = /"(?:[^"\\\r\n]|\\[^\r\n])*"|'(?:[^'\\\r\n]|\\[^\r\n])*'/u;
  const symbolPrefix = /(?<![\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}.?!'"]):/u;
  const quotedName = symbolPrefix.source + "(?:" + quoted.source + ")|(?:" + quoted.source + ")(?=[ \\t]*:)";
  const scan = new RegExp(["(" + quotedName + ")", literalStart.source, character.source,
    comment.source, "(" + identifier.source + ")"].join("|"), "gu");
  let token;
  while ((token = scan.exec(text)) && token.index <= offset) {
    if (token[1]) {
      if (offset < scan.lastIndex) {
        return {name: token[1], start: token.index, end: scan.lastIndex, call: false};
      }
    } else if (token[2]) {
      if (offset < scan.lastIndex) {
        const call = /^[ \t]*\(/.test(text.slice(scan.lastIndex));
        const name = token[2];
        const leaf = name.lastIndexOf(".") + 1;
        if (call && leaf && /^[\p{Ll}\p{Lo}_]/u.test(name) &&
            !name.startsWith("__MODULE__.") && offset >= token.index + leaf) {
          return {name: name.slice(leaf), start: token.index + leaf, end: scan.lastIndex, call};
        }
        return {name, start: token.index, end: scan.lastIndex, call};
      }
    } else if (!character.test(token[0]) && !token[0].startsWith("#")) {
      scan.lastIndex = skipString(text, token[0], scan.lastIndex);
    }
  }
}

function quotedLiteralAt(text, offset) {
  const scan = new RegExp([literalStart.source, character.source, comment.source].join("|"), "gu");
  const line = lineStart(text, offset);
  let token;

  while ((token = scan.exec(text)) && token.index < offset) {
    const [opener] = token;
    if (opener.startsWith("#") || character.test(opener)) continue;

    const valueStart = scan.lastIndex;
    scan.lastIndex = skipString(text, opener, valueStart);
    if (scan.lastIndex < offset) continue;
    if (opener !== '"' || token.index < line) return;

    const body = /(?:\\[^\r\n]|[^"\\\r\n])*/y;
    body.lastIndex = valueStart;
    const raw = body.exec(text)[0];
    if (offset > body.lastIndex || raw.includes("#{")) return;

    const symbol = /(?<![\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}?!'"]):$/u.test(text.slice(line, token.index));
    return {
      start: token.index - Number(symbol),
      end: text[body.lastIndex] === '"' ? body.lastIndex + 1 : offset,
      symbol
    };
  }
}

module.exports = {blockEnd, hoverToken, quotedLiteralAt};
