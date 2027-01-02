import create from "./bridge.mjs";

// Own exactly one instance and return a synchronous JSON request function.
export default async function instantiate(wasm, stdlib, files) {
  let memory;
  const api = await create({
    instantiateWasm(imports, ready) {
      imports.asyncify = {};
      for (const { module, name } of WebAssembly.Module.imports(wasm)) {
        if (module === "asyncify") {
          imports.asyncify[name] = () => { throw Error("Unexpected fiber switch " + name); };
        }
      }
      const instance = new WebAssembly.Instance(wasm, imports);
      memory = instance.exports.memory;
      ready(instance, wasm);
      return instance.exports;
    },
  });
  const mem = api.FS;
  mem.mkdir("/stdlib");
  for (const [name, text] of stdlib.sources) {
    const file = "/stdlib/" + name;
    mem.mkdirTree(file.slice(0, file.lastIndexOf("/")));
    mem.writeFile(file, text);
  }
  for (const [name, target] of stdlib.links) {
    const file = "/stdlib/" + name;
    mem.mkdirTree(file.slice(0, file.lastIndexOf("/")));
    mem.symlink(target, file);
  }
  mem.mkdir("/workspace");
  for (const [name, text] of Object.entries(files)) {
    const parts = name.split("/");
    if (typeof text !== "string" || parts.some(part => !part || part === "." || part === ".." || /[\\\0]/.test(part))) {
      throw Error("Invalid workspace path");
    }
    const file = "/workspace/" + name;
    mem.mkdirTree(file.slice(0, file.lastIndexOf("/")));
    mem.writeFile(file, text);
  }
  api._opal_boot();
  const encoder = new TextEncoder();
  const decoder = new TextDecoder("utf-8", { fatal: true });
  return function request(message) {
    const bytes = encoder.encode(JSON.stringify(message));
    const ptr = api._malloc(bytes.length);
    if (!ptr) throw Error("WASM allocation failed");
    try {
      new Uint8Array(memory.buffer, ptr, bytes.length).set(bytes);
      const response = api._opal_request(ptr, bytes.length);
      const size = api._opal_response_size();
      if (!response || size <= 0) throw Error("Missing WASM response");
      return JSON.parse(decoder.decode(new Uint8Array(memory.buffer, response, size)));
    } finally {
      api._free(ptr);
    }
  };
}
