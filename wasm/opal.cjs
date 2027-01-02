// The Node host reads the same assets that browser workers fetch.
const fs = require("node:fs/promises");
const path = require("node:path");
const {gunzipSync} = require("node:zlib");

module.exports = async function createOpal(files = {}) {
  const [{default: instantiate}, wasm, archive] = await Promise.all([
    import("./runtime.mjs"),
    fs.readFile(path.join(__dirname, "bridge.wasm")).then(WebAssembly.compile),
    fs.readFile(path.join(__dirname, "stdlib.json.gz")),
  ]);
  return instantiate(wasm, JSON.parse(gunzipSync(archive)), files);
};
