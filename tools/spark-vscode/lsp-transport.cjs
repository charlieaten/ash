const {rustFrameDecoder, rustFrameEncoder} = require("./editor-core.cjs");

function contentLength(headers) {
  const match = /^Content-Length:[ \t]*(\d+)[ \t]*\r?$/im.exec(headers.toString("ascii"));
  const length = match && Number(match[1]);
  return match && length <= 0x7fffffff ? length : undefined;
}

function javascriptFrameDecoder() {
  let pending = Buffer.alloc(0);
  let bodyLength;

  return {
    append(chunk) {
      pending = Buffer.concat([pending, chunk]);
    },
    next() {
      if (bodyLength === undefined) {
        const boundary = pending.indexOf("\r\n\r\n");
        if (boundary === -1) return undefined;
        bodyLength = contentLength(pending.subarray(0, boundary));
        if (bodyLength === undefined) throw new Error("Missing or invalid LSP Content-Length header");
        pending = pending.subarray(boundary + 4);
      }
      if (pending.length < bodyLength) return undefined;
      const payload = pending.subarray(0, bodyLength).toString("utf8");
      pending = pending.subarray(bodyLength);
      bodyLength = undefined;
      return payload;
    },
    close() {}
  };
}

function javascriptFrameEncoder(payload) {
  const body = Buffer.from(payload, "utf8");
  return Buffer.concat([Buffer.from(`Content-Length: ${body.length}\r\n\r\n`), body]);
}

function connect(input, output, receive, onError) {
  const encode = rustFrameEncoder ?? javascriptFrameEncoder;
  const decoder = rustFrameDecoder?.() ?? javascriptFrameDecoder();
  function close() { decoder.close(); }

  input.once("end", close);
  input.once("close", close);
  input.on("data", chunk => {
    try {
      decoder.append(chunk);
      let payload;
      while ((payload = decoder.next()) !== undefined) receive(JSON.parse(payload));
    } catch (error) {
      close();
      if (!onError) throw error;
      input.pause();
      onError(error);
    }
  });

  return message => {
    output.write(encode(JSON.stringify({jsonrpc: "2.0", ...message})));
  };
}

module.exports = {connect};
