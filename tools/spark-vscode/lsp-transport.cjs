const {rustContentLength} = require("./editor-core.cjs");

const contentLength = rustContentLength ?? (headers => {
  const match = /^Content-Length:[ \t]*(\d+)[ \t]*\r?$/im.exec(headers.toString("ascii"));
  const length = match && Number(match[1]);
  return match && length <= 0x7fffffff ? length : undefined;
});

function connect(input, output, receive, onError) {
  let pending = Buffer.alloc(0);
  let bodyLength;

  function parse(chunk) {
    pending = Buffer.concat([pending, chunk]);
    while (pending.length) {
      if (bodyLength === undefined) {
        const boundary = pending.indexOf("\r\n\r\n");
        if (boundary === -1) return;
        bodyLength = contentLength(pending.subarray(0, boundary));
        if (bodyLength === undefined) throw new Error("Missing or invalid LSP Content-Length header");
        pending = pending.subarray(boundary + 4);
      }
      if (pending.length < bodyLength) return;
      const message = JSON.parse(pending.subarray(0, bodyLength).toString("utf8"));
      pending = pending.subarray(bodyLength);
      bodyLength = undefined;
      receive(message);
    }
  }

  input.on("data", chunk => {
    try {
      parse(chunk);
    } catch (error) {
      if (!onError) throw error;
      input.pause();
      onError(error);
    }
  });

  return message => {
    const body = Buffer.from(JSON.stringify({jsonrpc: "2.0", ...message}), "utf8");
    output.write(Buffer.concat([Buffer.from(`Content-Length: ${body.length}\r\n\r\n`), body]));
  };
}

module.exports = {connect};
