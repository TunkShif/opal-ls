// Replay identical requests through the native dispatcher and the WASM C ABI.
const assert = require("node:assert/strict");
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const path = require("node:path");
const { loadModule } = require("./verify.cjs");

const files = {
  "shard.yml": "name: demo\n",
  "support.cr": "class Calculator\n def self.double(x : Int32) : Int32\n x * 2\n end\nend\n",
  "demo.cr": 'require "./support"\n',
};
const text = files["demo.cr"] + 'label = "😀"; value = Calculator.double(7)\nvalue.to_s\n';
const cases = [];
let revision = 0;
function add(op, fields = {}, error, check) {
  const id = cases.length + 1;
  const raw = JSON.stringify({v: 1, id, op, revision, path: "demo.cr", ...fields});
  if (!error && ["open", "close", "change"].includes(op)) revision++;
  cases.push({raw, id, revision, error, check});
}
cases.push({raw: "{", id: null, revision, error: "invalid_json"});
add("open", {text}, "not_initialized");
add("init", {v: 2}, "unsupported_version");
add("init");
add("init", {}, "already_initialized");
add("open", {text, path: "../outside.cr"}, "invalid_path");
add("open", {text});
add("open", {text}, "already_open");
add("change", {revision: 0, text: ""}, "stale_revision");
add("query", {kind: "hover", line: 1, column: 10}, "invalid_position");
add("query", {kind: "hover", line: 99, column: 0}, "invalid_position");
add("query", {kind: "hover", line: 2, column: 1}, null, h => assert.match(h.markdown, /value : Int32/));
add("query", {kind: "definition", line: 1, column: 34}, null, ds => assert.equal(ds[0].path, "support.cr"));
add("query", {kind: "definition", line: 2, column: 7}, null, ds => assert(ds[0].path.startsWith("/stdlib/")));
add("query", {kind: "references", line: 1, column: 34}, null, rs => assert.equal(rs.length, 2));
add("query", {kind: "completion", line: 2, column: 6}, null, labels => assert(labels.includes("to_s")));
add("query", {kind: "unknown", line: 0, column: 0}, "unsupported_query");
for (let i = 0; i < 10; i++) {
  add("change", {text: text.replace("(7)", '("bad")')});
  add("query", {kind: "diagnostics"}, null, ds => assert.equal(ds[0].code, "call.no_overload"));
  add("change", {text});
  add("query", {kind: "diagnostics"}, null, ds => assert.deepEqual(ds, []));
}
const bare = 'def double(x : Int32); x * 2; end\ndouble("bad")\nvalue : String = 42\n';
add("change", {text: bare});
add("query", {kind: "diagnostics"}, null, ds =>
  assert.deepEqual(ds.map(d => d.code), ["call.no_overload", "type.assign_mismatch"]));
add("change", {text: 'def g(x); x.no_such_method; end\ng(1)\nclass V; def f; yield; end; end\nV.new.f\n'});
add("query", {kind: "diagnostics"}, null, ds =>
  assert.deepEqual(ds.map(d => d.code), ["call.undefined_method", "call.arity"]));
add("change", {text});
add("query", {kind: "diagnostics"}, null, ds => assert.deepEqual(ds, []));
add("open", {path: "support.cr", text: files["support.cr"]});
add("query", {kind: "diagnostics", revision: revision - 1}, "stale_revision");
add("close", {path: "support.cr"});
add("close");
add("query", {kind: "diagnostics"}, "not_open");
add("open", {text});
add("close", {revision: revision - 2}, "stale_revision");
add("close");

function check(replies) {
  assert.equal(replies.length, cases.length);
  cases.forEach(({id, revision, error, check}, i) => {
    const reply = replies[i];
    assert.deepEqual([reply.v, reply.id, reply.revision], [1, id, revision]);
    assert.equal(reply.error, error || undefined, JSON.stringify(reply));
    if (error) assert(!("result" in reply));
    else if (check) check(reply.result);
    else assert.equal(reply.result, true);
  });
}

async function run(mode, dir) {
  const stdlib = path.join(dir, "stdlib");
  const baseline = path.join(dir, "bridge.json");
  if (mode === "native") {
    const root = fs.mkdtempSync(path.join(dir, "workspace-"));
    for (const [name, source] of Object.entries(files)) fs.writeFileSync(path.join(root, name), source);
    const result = execFileSync(path.join(dir, "native-bridge"), [root, stdlib], {
      input: cases.map(c => c.raw + "\n").join(""), encoding: "utf8",
    });
    const replies = result.split("\n").filter(s => s.startsWith("REPLY ")).map(s => JSON.parse(s.slice(6)));
    check(replies);
    fs.writeFileSync(baseline, JSON.stringify(replies));
  } else {
    assert.equal(mode, "wasm");
    const {instance, memory} = await loadModule(path.join(dir, "bridge"), stdlib, []);
    instance.FS.mkdir("/workspace");
    for (const [name, source] of Object.entries(files)) instance.FS.writeFile("/workspace/" + name, source);
    instance._opal_boot();
    const decoder = new TextDecoder("utf-8", {fatal: true});
    const replies = cases.map(({raw}) => {
      const bytes = new TextEncoder().encode(raw);
      const ptr = instance._malloc(bytes.length);
      assert(ptr);
      try {
        new Uint8Array(memory.buffer, ptr, bytes.length).set(bytes);
        const reply = instance._opal_request(ptr, bytes.length);
        const size = instance._opal_response_size();
        assert(reply && size > 0);
        return JSON.parse(decoder.decode(new Uint8Array(memory.buffer, reply, size)));
      } finally {
        instance._free(ptr);
      }
    });
    check(replies);
    assert.deepEqual(replies, JSON.parse(fs.readFileSync(baseline, "utf8")));
  }
  console.log(mode, cases.length, "bridge checks passed");
}

run(...process.argv.slice(2)).catch(error => {
  console.error(error);
  process.exitCode = 1;
});
