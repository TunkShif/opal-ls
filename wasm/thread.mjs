import instantiate from "./runtime.mjs";

async function asset(name) {
  const response = await fetch(new URL(name, import.meta.url));
  if (!response.ok) throw Error(name + " returned HTTP " + response.status);
  return response;
}

async function loadWasm() {
  const response = await asset("bridge.wasm");
  const type = response.headers.get("content-type")?.split(";", 1)[0].trim().toLowerCase();
  if (type === "application/wasm") {
    return WebAssembly.compileStreaming(response);
  }
  return WebAssembly.compile(await response.arrayBuffer());
}

async function loadStdlib() {
  const bytes = new Uint8Array(await (await asset("stdlib.json.gz")).arrayBuffer());
  // Some hosts serve the archive with Content-Encoding and fetch decodes it.
  if (bytes[0] === 0x1f && bytes[1] === 0x8b) {
    const stream = new Blob([bytes]).stream().pipeThrough(new DecompressionStream("gzip"));
    return new Response(stream).json();
  }
  return JSON.parse(new TextDecoder().decode(bytes));
}

// The first message provides the disk snapshot. Queue requests on one
// promise so edits sent while the module loads keep their submission order
// and a fatal error prevents later queued messages from touching the module.
let dead = false;
function fail(error) {
  if (dead) return;
  dead = true;
  self.postMessage({fatal: error?.message || String(error)});
  self.close();
}
self.onmessage = ({data: files}) => {
  let queue = Promise.all([loadWasm(), loadStdlib()])
    .then(([wasm, stdlib]) => instantiate(wasm, stdlib, files));
  queue.catch(fail);
  self.onmessage = ({data}) => {
    queue = queue.then(request => {
      if (dead) return request;
      self.postMessage(request(data));
      return request;
    });
    queue.catch(fail);
  };
};
