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
check().catch(error => { console.error(error); process.exitCode = 1; });
