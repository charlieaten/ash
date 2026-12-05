function connect(input, output, receive, onError) {
  let pending = Buffer.alloc(0);
  let bodyLength;

  function parse(chunk) {
    pending = Buffer.concat([pending, chunk]);
    while (pending.length) {
      if (bodyLength === undefined) {
        const boundary = pending.indexOf("\r\n\r\n");
        if (boundary === -1) return;
        const headers = pending.subarray(0, boundary).toString("ascii");
        const length = /^Content-Length: (\d+)\r?$/im.exec(headers);
        if (!length) throw new Error("Missing LSP Content-Length header");
        bodyLength = Number(length[1]);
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
