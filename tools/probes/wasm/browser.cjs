// Test only the files shipped in the archive, under a nested static URL.
const fs = require("node:fs");
const http = require("node:http");
const path = require("node:path");
const {once} = require("node:events");
const {execFileSync} = require("node:child_process");
const scratch = path.resolve("build/wasm-browser");
const playwright = require(path.join(scratch, "node_modules/playwright"));

async function exercise() {
  const {default: createWorker} = await import("./assets/opal/browser.mjs");
  function check(ok, label) {
    if (!ok) throw Error(label);
  }
  async function rejects(promise, expected) {
    try {
      await promise;
    } catch (err) {
      if (err.message.includes(expected)) return;
      throw err;
    }
    throw Error("Expected " + expected);
  }

  const start = performance.now();
  const file = "demo.cr";
  const support = "lib/math.cr";
  const math = "class Calculator\n def self.double(x : Int32) : Int32\n x * 2\n end\nend\n";
  const text = 'require "./lib/math"\nlabel = "😀"; value = Calculator.double(7)\nvalue.to_s\n';
  const client = await createWorker({"shard.yml": "name: demo\n", [file]: text, [support]: math});
  const ready = performance.now();
  const diagnostics = () => client.query(file, "diagnostics");
  const pos = {line: 1, column: 34};
  try {
    // Once initialized, the worker must serve even stdlib queries offline.
    await globalThis.setOffline(true);
    await rejects(client.setText("../escape.cr", ""), "invalid_path");
    await client.setText(file, text);
    await rejects(client.query(file, "hover", {line: 1, column: 10}), "invalid_position");
    check((await client.query(file, "hover", {line: 2, column: 1})).markdown.includes("Int32"), "hover");
    check((await client.query(file, "definition", pos))[0].path === support, "workspace definition");
    check((await client.query(file, "definition", {line: 2, column: 7}))[0].path.startsWith("/stdlib/"), "stdlib definition");
    check((await client.query(file, "completion", {line: 2, column: 6})).includes("to_s"), "completion");
    check((await client.query(file, "references", pos)).length === 2, "references");

    const stale = rejects(diagnostics(), "stale_revision");
    await Promise.all([stale, client.setText(file, text.replace("(7)", '("bad")')), client.setText(file, text)]);
    check((await diagnostics()).length === 0, "queued corrections");
    const initial = rejects(diagnostics(), "stale_revision");
    await client.setText(support, math.replace("x : Int32", "x : String").replace("x * 2", "42"));
    await initial;
    check((await diagnostics())[0]?.code === "call.no_overload", "dependency invalidation");
    await globalThis.setOffline(false);
    const pending = rejects(diagnostics(), "Worker restarted");
    const edit = rejects(client.setText(file, text.replace("(7)", '("bad")')), "Worker restarted");
    await Promise.all([pending, edit, client.restart()]);
    check((await diagnostics()).length === 0, "restore two overlays");
    await client.close(support);
    check((await diagnostics())[0]?.code === "call.no_overload", "revert dependency");
    await client.setText(file, "def g(x); x.no_such_method; end\ng(1)\nclass V; def f; yield; end; end\nV.new.f\n");
    check((await diagnostics()).map(d => d.code).join() === "call.undefined_method,call.arity", "method diagnostics");
    await client.close(file);
    await rejects(diagnostics(), "not_open");
  } finally {
    await client.dispose();
  }
  await rejects(client.restart(), "Worker stopped");
  return {init_ms: Math.round(ready - start), total_ms: Math.round(performance.now() - start)};
}

function serve(dir) {
  return http.createServer((req, res) => {
    if (req.url === "/demo/") {
      res.writeHead(200, {"Content-Type": "text/html"});
      return res.end("<!doctype html><title>Opal worker check</title>");
    }
    const name = /^\/demo\/assets\/opal\/([a-z]+\.mjs|bridge\.wasm|stdlib\.json\.gz)$/.exec(req.url)?.[1];
    if (!name || !fs.existsSync(path.join(dir, name))) {
      res.writeHead(404);
      return res.end();
    }
    const mime = name.endsWith(".mjs") ? "text/javascript" :
      name.endsWith(".wasm") ? "application/wasm" : "application/gzip";
    res.writeHead(200, {"Content-Type": mime, "Cache-Control": "no-store"});
    fs.createReadStream(path.join(dir, name)).pipe(res);
  });
}

async function run(engine, url) {
  const browser = await playwright[engine].launch();
  try {
    const page = await browser.newPage();
    page.on("pageerror", error => console.error(engine, error.message));
    page.on("console", msg => { if (msg.type() === "error") console.error(engine, msg.text()); });
    await page.exposeFunction("setOffline", value => page.context().setOffline(value));
    await page.goto(url);
    let timer;
    try {
      const timeout = new Promise((_, reject) => {
        timer = setTimeout(() => reject(Error("Worker check timed out")), 120000);
      });
      const result = await Promise.race([page.evaluate(exercise), timeout]);
      console.log(engine, browser.version(), "passed", result);
    } finally {
      clearTimeout(timer);
    }
  } finally {
    await browser.close();
  }
}

async function main() {
  const dir = fs.mkdtempSync(path.join(scratch, "extracted-"));
  const server = serve(dir);
  try {
    execFileSync("tar", ["-xzf", "build/wasm/opal-wasm.tar.gz", "-C", dir]);
    server.listen(0, "127.0.0.1");
    await once(server, "listening");
    const engines = (process.env.WASM_BROWSERS || "chromium").trim().split(/\s+/).filter(Boolean);
    if (!engines.length) throw Error("WASM_BROWSERS must name at least one Playwright engine");
    for (const engine of engines) {
      if (!playwright[engine]) throw Error("Unknown Playwright engine: " + engine);
      try {
        await run(engine, "http://127.0.0.1:" + server.address().port + "/demo/");
      } catch (error) {
        console.error(engine, error);
        process.exitCode = 1;
      }
    }
  } finally {
    server.close();
    fs.rmSync(dir, {recursive: true, force: true});
  }
}
main().catch(error => { console.error(error); process.exitCode = 1; });
