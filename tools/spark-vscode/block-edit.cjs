// Scan lexical block keywords while skipping strings, comments, and atom literals.
const tokens = /"""[\s\S]*?(?:"""|(?![\s\S]))|"(?:[^"\\\r\n]|\\[^\r\n])*(?:"|(?=\r?$))|#[^\r\n]*|(?<![A-Za-z_0-9.:])(do|end)(?![A-Za-z_0-9.?!:])/gm;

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

  for (const token of text.matchAll(tokens)) {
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

function lineStart(text, offset) {
  if (offset === 0) return 0;
  return Math.max(text.lastIndexOf("\n", offset - 1), text.lastIndexOf("\r", offset - 1)) + 1;
}

function leadingWhitespace(text) {
  return /^[ \t]*/.exec(text)[0];
}

module.exports = {blockEnd};
