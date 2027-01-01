"""Measure GC and process memory, view churn and tab revisit latency.

Run after make release. Set OPAL_BIN to compare builds against the same
checkout. Use --limit 0 for unbounded residency or omit for the build default.
"""
import argparse
import json
from pathlib import Path
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from lsp_client import Client, REPO, uri_for

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--limit", type=int)
parser.add_argument("--count", type=int, default=20)
parser.add_argument("--cycle", type=int, default=0, help="Revisit the most recent N open tabs three times")
parser.add_argument("--hover", action="store_true", help="Also populate typing engines")
args = parser.parse_args()
root = Path(REPO)
paths = [str(p) for p in sorted((root / "tools/probes").glob("*.cr"))
         if 'require "../../src/opal"' in p.read_text()][:args.count]
if len(paths) != args.count or args.count < 2:
    parser.error("need at least two and enough independent Opal probe entrypoints")
if not 0 <= args.cycle <= args.count:
    parser.error("--cycle must be between zero and --count")
shared = str(root / "src/opal.cr")
options = {"diagnostics": {"enabled": False}, "warmup": {"enabled": False}}
if args.limit is not None:
    options["budgets"] = {"maxNonProjectViews": args.limit}


def snap(client, mode, phase, **extra):
    stats = client.request("opal/memoryStats", {"gc": True, "trim": True})
    index = stats["indexes"][0]
    print(json.dumps(dict(mode=mode, phase=phase, live=stats["gc"]["live_bytes"],
                          os=stats["os"], views=index["view_stats"],
                          typings=stats["typings"]["count"], builds=index["rebuilds"],
                          evictions=index.get("view_evictions"),
                          expansion_cache=index["expansion_cache"], **extra)), flush=True)


def tokens(client, path):
    start = time.monotonic()
    result = client.request("textDocument/semanticTokens/range", {
        "textDocument": {"uri": uri_for(path)},
        "range": {"start": {"line": 1, "character": 0}, "end": {"line": 5, "character": 0}},
    })
    return result, round((time.monotonic() - start) * 1000, 3)


def replay(mode):
    client = Client(str(root), init_options=options)
    try:
        snap(client, mode, "baseline")
        if mode == "shared":
            client.open(shared)
        elif mode == "all":
            for path in paths:
                client.open(path)
                client.request("textDocument/selectionRange", {
                    "textDocument": {"uri": uri_for(path)}, "positions": [{"line": 2, "character": 1}]})
            snap(client, mode, "syntax")
        expected = {}
        for path in paths:
            if mode != "all":
                client.open(path)
            expected[path], _ = tokens(client, path)
            if args.hover:
                lines = Path(path).read_text().splitlines()
                row, col = next(((i, line.index("Opal")) for i, line in enumerate(lines)
                                 if "Opal" in line and not line.lstrip().startswith("#")), (2, 0))
                client.request("textDocument/hover", client.at(path, row, col))
            if mode != "all":
                client.close_doc(path)
        snap(client, mode, "queried")
        if mode == "all" and args.cycle:
            for trial in range(3):
                total = 0
                for path in paths[-args.cycle:]:
                    result, elapsed = tokens(client, path)
                    if result != expected[path]:
                        raise RuntimeError(f"token mismatch while cycling: {path}")
                    total += elapsed
                snap(client, mode, "cycle", trial=trial, cycle_ms=round(total, 3))
        if mode == "shared":
            client.close_doc(shared)
        elif mode == "all":
            for path in paths:
                client.close_doc(path)
        snap(client, mode, "closed")
        times = []
        for path in [paths[-1], paths[0]]:
            client.open(path)
            for _ in range(2):
                result, elapsed = tokens(client, path)
                if result != expected[path]:
                    raise RuntimeError(f"token mismatch on revisit: {path}")
                times.append(elapsed)
            client.close_doc(path)
        snap(client, mode, "revisited", recent_then_old_ms=times)
    finally:
        client.close()


for scenario in ("all", "serial", "shared"):
    replay(scenario)
