"""Measure selection barriers behind edits and workspace symbol queries."""
import argparse
import hashlib
import json
from pathlib import Path
from statistics import median
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from lsp_client import Client, REPO, uri_for

path = str(Path(REPO) / "src/opal/workspace/index.cr")
doc = {"uri": uri_for(path)}
params = {"textDocument": doc, "positions": [{"line": 2, "character": 1}]}
symbol = "workspace/symbol"
queries = ["i", "in", "ind", "inde", "index"]
samples = {}
digests = {}


def barrier():
    result = client.request("textDocument/selectionRange", params)
    if not isinstance(result, list) or len(result) != 1:
        raise RuntimeError(f"unexpected barrier response: {result}")


def timed(name, work):
    start = time.monotonic()
    work()
    barrier()
    samples.setdefault(name, []).append((time.monotonic() - start) * 1000)


def edits(count, separate):
    point = {"line": 0, "character": 0}
    edit = {"range": {"start": point, "end": point}, "text": " " * (10 // count)}
    if separate:
        for _ in range(count):
            client.change_edits(path, [edit])
    else:
        client.change_edits(path, [edit] * count)


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--check-cancel", action="store_true", help="Require explicit workspace symbol cancellation")
args = parser.parse_args()
client = Client(REPO, init_options={"diagnostics": {"enabled": False}, "warmup": {"enabled": False}})
try:
    text = client.open(path)
    barrier()
    for _ in range(9):
        timed("idle", lambda: None)
        for name, count, separate in [("separate", 10, True), ("batched", 10, False), ("one", 1, False)]:
            timed(name, lambda: edits(count, separate))
            client.change(path, text)
            barrier()
        for label in ("after_edit", "repeat"):
            requests = []
            timed(label, lambda: requests.extend(client.send_request(symbol, {"query": q}) for q in queries))
            for query, rid in zip(queries, requests):
                result = client.wait(rid)[0]["result"]
                digest = hashlib.sha256(json.dumps(result, sort_keys=True).encode()).hexdigest()
                if digests.setdefault(query, digest) != digest:
                    raise RuntimeError(f"symbol results changed for {query}")
    if args.check_cancel:
        client.change(path, text)
        rid = client.send_request(symbol, {"query": ""})
        client.cancel(rid)
        response, _ = client.wait(rid)
        if response.get("error", {}).get("code") != -32800:
            raise RuntimeError("expected RequestCancelled")
        barrier()
    print(json.dumps({"median_ms": {k: round(median(v), 3) for k, v in samples.items()}, "digests": digests}))
finally:
    client.close()
