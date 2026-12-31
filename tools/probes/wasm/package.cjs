const assert = require("node:assert/strict");
const path = require("node:path");
const createOpal = require(path.resolve(process.argv[2], "opal.cjs"));

async function check() {
  const text = 'require "./lib/math"\nvalue = Calculator.double(7)\nvalue.to_s\n';
  const request = await createOpal({
    "shard.yml": "name: demo\n",
    "demo.cr": text,
    "lib/math.cr": "class Calculator\n def self.double(x : Int32) : Int32\n x * 2\n end\nend\n",
  });
  assert.equal(request({v: 1, id: 1, op: "init"}).result, true);
  const doc = {v: 1, path: "demo.cr"};
  assert.equal(request({...doc, id: 2, op: "open", revision: 0, text}).revision, 1);
  const query = {...doc, op: "query", revision: 1};
  assert.match(request({...query, id: 3, kind: "hover", line: 2, column: 1}).result.markdown, /Int32/);
  assert.equal(request({...query, id: 4, kind: "definition", line: 1, column: 20}).result[0].path, "lib/math.cr");
  assert.equal(request({...query, id: 5, op: "close"}).revision, 2);
  console.log("Extracted Opal WASM module passed");
}

async function checkWorker() {
  const createWorker = require(path.resolve(process.argv[2], "worker.cjs"));
  const file = "demo.cr";
  const support = "lib/math.cr";
  const text = 'require "./lib/math"\nvalue = Calculator.double(7)\nvalue.to_s\n';
  const math = "class Calculator\n def self.double(x : Int32) : Int32\n x * 2\n end\nend\n";
  const client = await createWorker({"shard.yml": "name: demo\n", [file]: text, [support]: math});
  const diagnostics = () => client.query(file, "diagnostics");
  try {
    await assert.rejects(client.setText("../bad.cr", ""), /invalid_path/);
    await client.setText(file, text);
    const old = assert.rejects(diagnostics(), /stale_revision/);
    const bad = client.setText(file, text.replace("(7)", '("x")'));
    const fixed = client.setText(file, text);
    const results = await Promise.all([old, bad, fixed, diagnostics()]);
    assert.deepEqual(results[3], []);
    await assert.rejects(client.query(file, "hover", {line: 99, column: 0}), /invalid_position/);
    const stale = assert.rejects(diagnostics(), /stale_revision/);
    await client.setText(support, math.replace("x : Int32", "x : String").replace("x * 2", "42"));
    await stale;
    assert.equal((await diagnostics())[0].code, "call.no_overload");
    const pending = assert.rejects(diagnostics(), /Worker restarted/);
    const queued = assert.rejects(client.setText(file, text.replace("(7)", '("x")')), /Worker restarted/);
    await Promise.all([pending, queued, client.restart()]);
    assert.deepEqual(await diagnostics(), []);
    await client.close(support);
    assert.equal((await diagnostics())[0].code, "call.no_overload");
    await client.close(file);
    await assert.rejects(diagnostics(), /not_open/);
  } finally {
    await client.dispose();
  }
  await assert.rejects(client.restart(), /Worker stopped/);
  console.log("Worker queue, stale reply and restart checks passed");
}

check().then(checkWorker).catch(error => { console.error(error); process.exitCode = 1; });
