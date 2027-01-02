// Node host for the experimental synchronous worker ABI.
const fs = require("node:fs");
const path = require("node:path");

module.exports = async function createOpal(files = {}) {
  const wasm = await WebAssembly.compile(fs.readFileSync(path.join(__dirname, "bridge.wasm")));
  let memory;
  const {default: create} = await import("./bridge.mjs");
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
  function mount(dir, dest) {
    mem.mkdir(dest);
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const src = path.join(dir, entry.name);
      const target = dest + "/" + entry.name;
      if (entry.isSymbolicLink()) mem.symlink(fs.readlinkSync(src), target);
      else if (entry.isDirectory()) mount(src, target);
      else if (entry.name === "VERSION" || entry.name.endsWith(".cr")) mem.writeFile(target, fs.readFileSync(src));
    }
  }
  mount(path.join(__dirname, "stdlib"), "/stdlib");
  mem.mkdir("/workspace");
  for (const [name, text] of Object.entries(files)) {
    const parts = name.split("/");
    if (parts.some(part => !part || part === "." || part === ".." || /[\\\0]/.test(part))) {
      throw Error("Invalid workspace path");
    }
    const file = "/workspace/" + name;
    mem.mkdirTree(path.posix.dirname(file));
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
};
