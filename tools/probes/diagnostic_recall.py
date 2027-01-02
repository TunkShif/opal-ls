#!/usr/bin/env python3
"""Compare single-site Crystal programs with the native diagnostic audit.

Run after make bin/probes/diag_audit. Each marker | identifies the expected
diagnostic start. Separate invalid programs keep the compiler's first error
from masking later sites. A known abstention must stay visible in the report.
"""
from collections import Counter
from dataclasses import dataclass
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
UNDEFINED = "call.undefined_method"
ARITY = "call.arity"
RETURN = "type.return_mismatch"
MISSING = "undefined method 'no_such_method'"
BLOCK = "expected to be invoked with a block"
WRONG = "must return Int32"
G = "def g(x); x.|no_such_method; end\n"
F = "class V; def f; yield; end; end\n"
R = 'class V; def f : |Int32; "bad"; end; end\n'


@dataclass(frozen=True)
class Case:
    name: str
    source: str
    rule: str
    compiler_error: str = ""
    outcome: str = "detected"
    events: int = 1
    reason: str = ""


CASES = [
    Case("uncalled", G, UNDEFINED, outcome="clean"),
    Case("positional", G + "g(1)", UNDEFINED, MISSING),
    Case("named", G + "g(x: 1)", UNDEFINED, MISSING),
    Case("repeated", G + 'g(1)\ng(1)\ng("s")', UNDEFINED, MISSING, events=2),
    Case("compatible", 'def g(x); x.|size; end\ng("ok")', UNDEFINED, outcome="clean"),
    Case("mixed", 'def g(x); x.|size; end\ng("ok")\ng(1)', UNDEFINED, "undefined method 'size'"),
    Case("instance", "class V; def g(x); x.|no_such_method; end; end\nV.new.g(1)", UNDEFINED, MISSING),
    Case("inactive", G + "def h; g(1); end", UNDEFINED, outcome="clean"),
    Case("transitive", G + "def h; g(1); end\nh", UNDEFINED, MISSING,
         "incomplete", reason="calls.unknown_receiver"),
    Case("bare", "def f(x); end\n|f", ARITY, "wrong number of arguments"),
    Case("fallback", 'def f(x : String); end\nclass V; def f(x : Int32); end; '
         'def run; |f("ok"); end; end\nV.new.run', ARITY, outcome="clean"),
    Case("constructor", "class V; def initialize; yield; end; end\nV.|new", ARITY, BLOCK),
    Case("implicit", F + "V.new.|f", ARITY, BLOCK),
    Case("provided", F + "V.new.|f { 1 }", ARITY, outcome="clean"),
    Case("explicit", "class V; def f(&); end; end\nV.new.|f", ARITY, BLOCK),
    Case("forward", "def run(&); yield; end\ndef f; run { yield }; end\n|f", ARITY, BLOCK),
    Case("overloads", "def f; 1; end\ndef f; yield; end\n|f\nf { 1 }", ARITY, outcome="clean"),
    Case("macro", "def f; {% if false %} yield {% end %}; end\n|f", ARITY, BLOCK, "unsupported"),
    Case("called_return", R + "V.new.f", RETURN, WRONG),
    Case("uncalled_return", R, RETURN, outcome="editor"),
    Case("matching_return", R.replace('"bad"', "1") + "V.new.f", RETURN, outcome="clean"),
]


def compare(case, project):
    marked, tail = case.source.split("|")
    line = marked.count("\n") + 1
    col = len(marked.split("\n")[-1].encode()) + 1
    src = project / "src/app.cr"
    src.write_text(marked + tail + "\n", encoding="utf-8")
    result = subprocess.run(["crystal", "build", "--no-codegen", "--no-color", str(src)],
                            text=True, capture_output=True)
    output = result.stdout + result.stderr
    if (result.returncode != 0) != bool(case.compiler_error) or case.compiler_error not in output:
        raise RuntimeError(f"{case.name}: unexpected Crystal result\n{output}")
    report = project / "audit.json"
    subprocess.run([ROOT / "bin/probes/diag_audit", project, "--prefix", "src", "--json", report],
                   check=True, stdout=subprocess.DEVNULL)
    data = json.loads(report.read_text())
    sites = [(d["file"], d["line"], d["col"], d["code"]) for d in data["findings"]]
    expected = case.outcome in ("detected", "editor")
    events = data["rejected_by_rule"].get(case.rule, 0)
    ok = (data["files"] == 1 and sites == ([("src/app.cr", line, col, case.rule)] if expected else [])
          and data["distinct_by_rule"] == ({case.rule: 1} if expected else {})
          and events == (case.events if expected else 0)
          and (not case.reason or case.reason in data["incomplete_reasons"]))
    if not ok:
        print(f"{case.name}: expected {case.outcome} at {line}:{col}, got {sites}, "
              f"events={events}, incomplete={data['incomplete_reasons']}")
    if not ok and expected and not sites:
        return "missed", events
    return case.outcome if ok else "unexpected", events


def main():
    os.environ.update(CRYSTAL_CACHE_DIR=str(ROOT / ".crystal-cache"),
                      PKG_CONFIG_PATH=str(ROOT / "build/pkgconfig"))
    print(subprocess.check_output(["crystal", "--version"], text=True).splitlines()[0])
    counts = {}
    failures = 0
    with tempfile.TemporaryDirectory(prefix="opal-recall-") as tmp:
        project = Path(tmp)
        (project / "src").mkdir()
        (project / "shard.yml").write_text("name: app\n")
        for case in CASES:
            outcome, events = compare(case, project)
            failures += outcome != case.outcome
            tally = counts.setdefault(case.rule, Counter())
            tally[outcome] += 1
            tally["rejected_events"] += events
            if case.outcome in ("unsupported", "incomplete"):
                print(case.name, outcome, case.reason)
    for rule, tally in counts.items():
        print(rule, dict(tally))
    raise SystemExit(bool(failures))


if __name__ == "__main__":
    main()
