// Compare a single-use Emscripten module against the native session probe.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

function answers(text) {
  return text.split("\n").filter(line => !/ INFO - opal\.workspace: indexed /.test(line)).join("\n").trim();
}

async function verify(prefix, baseline) {
  const bytes = fs.readFileSync(prefix + ".wasm");
  const module = new WebAssembly.Module(bytes);
  const expected = answers(fs.readFileSync(baseline, "utf8"));
  assert.match(expected, /^recovered\n/);
  assert.match(expected, /value : Int32/);
  assert.match(expected, /SESSION_OK$/);
  const output = [];
  const create = require(path.resolve(prefix + ".js"));
  const instance = await create({
    print(line) { output.push(line); },
    instantiateWasm(imports, ready) {
      // Synchronous sessions must never switch fibers. Trap instead of
      // silently accepting an unexpected unwind or rewind.
      imports.asyncify = {};
      for (const { module: owner, name } of WebAssembly.Module.imports(module)) {
        if (owner === "asyncify") {
          imports.asyncify[name] = () => { throw Error("Unexpected Asyncify call " + name); };
        }
      }
      const wasm = new WebAssembly.Instance(module, imports);
      ready(wasm, module);
      return wasm.exports;
    },
  });
  instance._opal_probe_run();
  assert.equal(answers(output.join("\n")), expected);
  console.log("WASM session matches native output");
}

verify(...process.argv.slice(2)).catch(error => {
  console.error(error);
  process.exitCode = 1;
});
