const wordList = /~[wW](?:\((?:\\[\s\S]|[^)\\])*\)|\[(?:\\[\s\S]|[^\]\\])*\]|\{(?:\\[\s\S]|[^}\\])*\})[A-Za-z0-9]*/;

// Scan block keywords while skipping literals and comments.
const blockTokens = /"""[\s\S]*?(?:"""|(?![\s\S]))|(?<![A-Za-z_0-9?!])f"|"(?:[^"\\\r\n]|\\[^\r\n])*(?:"|(?=\r?$))|~r\/(?:\\[^\r\n]|[^/\\\r\n])*(?:\/[A-Za-z]*|(?=\r?$))|#[^\r\n]*|(?<![A-Za-z_0-9.:])(do|end)(?![A-Za-z_0-9.?!:])/gm;

const tokens = new RegExp(wordList.source + "|" + blockTokens.source, "gm");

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

  const scan = new RegExp(tokens);
  let token;
  while ((token = scan.exec(text))) {
    if (token[0] === 'f"') scan.lastIndex = skipTemplate(text, scan.lastIndex);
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
  const expressionTokens = /"""[\s\S]*?(?:"""|(?![\s\S]))|"(?:[^"\\\r\n]|\\[^\r\n])*(?:"|(?=\r?$))|(?<![A-Za-z_0-9?!])f"|~r\/(?:\\[^\r\n]|[^/\\\r\n])*(?:\/[A-Za-z]*|(?=\r?$))|#[^\r\n]*|[{}]|[\s\S]/my;
  const expression = new RegExp(wordList.source + "|" + expressionTokens.source, "my");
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
    }
  }

  return offset;
}

function lineStart(text, offset) {
  if (offset === 0) return 0;
  return Math.max(text.lastIndexOf("\n", offset - 1), text.lastIndexOf("\r", offset - 1)) + 1;
}

function leadingWhitespace(text) {
  return /^[ \t]*/.exec(text)[0];
}

module.exports = {blockEnd};
