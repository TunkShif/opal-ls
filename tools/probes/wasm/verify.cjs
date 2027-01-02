// Compare a single-use Emscripten module against the native session probe.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

function answers(text) {
  return text.split("\n").filter(line => !line.startsWith("METRIC ") && !/ INFO - opal\.workspace: indexed /.test(line)).join("\n").trim();
}

function mountStdlib(mem, root) {
  const start = performance.now();
  let files = 0, bytes = 0;
  function visit(dir, target) {
    mem.mkdir(target);
    for (const name of fs.readdirSync(dir).sort()) {
      const source = path.join(dir, name);
      const dest = target + "/" + name;
      const stat = fs.lstatSync(source);
      if (stat.isSymbolicLink()) {
        const link = fs.readlinkSync(source);
        assert(!path.isAbsolute(link), "Expected a relative stdlib symlink");
        mem.symlink(link, dest);
      } else if (stat.isDirectory()) {
        visit(source, dest);
      } else if (name === "VERSION" || name.endsWith(".cr")) {
        mem.writeFile(dest, fs.readFileSync(source));
        files++;
        bytes += stat.size;
      }
    }
  }
  visit(root, "/stdlib");
  console.log("METRIC files=%d bytes=%d mount_ms=%d", files, bytes, performance.now() - start);
}

async function loadModule(prefix, stdlib, output) {
  const start = performance.now();
  let memory;
  const bytes = fs.readFileSync(prefix + ".wasm");
  const module = new WebAssembly.Module(bytes);
  const create = path.basename(prefix) === "bridge"
    ? (await import(require("node:url").pathToFileURL(prefix + ".mjs"))).default
    : require(path.resolve(prefix + ".js"));
  const instance = await create({
    print(line) {
      if (line.startsWith("METRIC ")) console.log(line, "linear_bytes=" + memory.buffer.byteLength);
      output.push(line);
    },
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
      memory = wasm.exports.memory;
      ready(wasm, module);
      return wasm.exports;
    },
  });
  console.log("METRIC load_ms=%d", performance.now() - start);
  if (stdlib) mountStdlib(instance.FS, stdlib);
  return { instance, memory };
}

async function verify(prefix, baseline, stdlib) {
  const expected = answers(fs.readFileSync(baseline, "utf8"));
  assert.match(expected, /^recovered\n/);
  assert.match(expected, /value : Int32/);
  assert.match(expected, /SESSION_OK$/);
  if (stdlib) assert.match(expected, /LIFECYCLE_OK/);
  const output = [];
  const { instance } = await loadModule(prefix, stdlib, output);
  instance._opal_probe_run();
  assert.equal(answers(output.join("\n")), expected);
  console.log("WASM session matches native output");
}

module.exports = { loadModule };

if (require.main === module) verify(...process.argv.slice(2)).catch(error => {
  console.error(error);
  process.exitCode = 1;
});
