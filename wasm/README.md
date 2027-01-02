# Opal WASM for Node and browsers

Run `make wasm` in the repository root with Crystal, Shards, Node 24+
and Docker installed. The artifact is `build/wasm/opal-wasm.tar.gz`.
`make wasm-check` also tests the standalone IDE session and its lifecycle.
Run `make wasm-browser-check` after either build to test the archive in
headless Chromium (override `WASM_BROWSERS="chromium webkit"` to include
extra Playwright engines). It installs Playwright under `build/wasm-browser`.
On Linux, pass `PLAYWRIGHT_INSTALL_FLAGS=--with-deps` to install missing
system dependencies. The GitHub Actions workflow runs both checks before
uploading the archive as `opal-wasm`. The optional `make wasm-closure` regression check
remains separate because the pinned compiler produces invalid optimized
closure calls.

The builds share a scratch directory. Run them sequentially. Setup stages a
checksum-verified Linux x86_64 Crystal fork, LLVM 24 runtime, C libraries
and stdlib. Apple Silicon runs the compiler with ARM64 QEMU user mode.
The host compiler and Homebrew installation stay unchanged. Emscripten
links at -O2 in a pinned container. The default Crystal optimization avoids
the known release failure. See the [probe notes](../tools/probes/wasm/README.md)
for Linux prerequisites, checksums and the native compiler override.

## Use in a browser

Extract the archive to a directory served over HTTP or HTTPS. Keep the
filenames together and serve `.mjs` as JavaScript and `.wasm` as
`application/wasm`. Use a same-origin module script in the page.

```js
import createWorker from "./opal/browser.mjs";

const client = await createWorker({"shard.yml": "name: demo\n", "demo.cr": ""});
try {
  await client.setText("demo.cr", "value = 42\nvalue.to_s\n");
  console.log(await client.query("demo.cr", "hover", {line: 1, column: 1}));
  console.log(await client.query("demo.cr", "diagnostics"));
} finally {
  await client.dispose();
}
```

The browser fetches the module and one compressed stdlib snapshot in a
dedicated module worker. The host may gzip the WASM response. The loader
accepts `stdlib.json.gz` as raw gzip or HTTP-decoded JSON. Queries and edits
use private in-memory files and work offline after initialization. A restart
reloads the assets. Latest Chrome / Chromium is the supported browser target
(requiring WebAssembly exception handling, module workers and gzip
decompression); other modern engines such as WebKit work on a best-effort
basis.

Use trusted workspace snapshots with slash-separated relative paths and
UTF-8 text. Position columns count UTF-16 code units. Paths returned under
`/stdlib/` refer to read-only sources. See `wasm-bridge.md` for protocol details.

## Use with Node

Extract the archive into a new directory and run this from that directory.

```js
const createOpal = require("./opal.cjs");

async function main() {
  const text = "value = 42\nvalue.to_s\n";
  const request = await createOpal({"shard.yml": "name: demo\n", "demo.cr": text});
  const init = request({v: 1, id: 1, op: "init"});
  const opened = request({v: 1, id: 2, op: "open", path: "demo.cr", revision: init.revision, text});
  console.log(request({v: 1, id: 3, op: "query", path: "demo.cr",
    revision: opened.revision, kind: "hover", line: 1, column: 1}));
}
main().catch(console.error);
```

## Run queries off the main thread

Use the Node worker adapter for asynchronous requests. It initializes the
session and manages request IDs and workspace revisions.

```js
const createWorker = require("./worker.cjs");

async function check() {
  const client = await createWorker({"shard.yml": "name: demo\n", "demo.cr": ""});
  try {
    await client.setText("demo.cr", "value = 42\nvalue.to_s\n");
    console.log(await client.query("demo.cr", "hover", {line: 1, column: 1}));
    await client.close("demo.cr");
  } finally {
    await client.dispose();
  }
}
check().catch(console.error);
```

`setText` opens or replaces an overlay. Calls are processed in submission
order. A query overtaken by a later edit rejects with `stale_revision`.
Discard that result and query the latest state. Calling `restart()` terminates
the worker, rejects pending requests and reopens the latest submitted text
of every open document over the original file snapshot. Await restart before
resuming work. Calling `dispose()` permanently stops the client.

Both adapters share the same request queue, overlay recovery and runtime.
The package includes TypeScript declarations, the Emscripten module and
glue, the source stdlib, compiler versions, license files and the worker
contract. Each factory call creates an isolated session.
