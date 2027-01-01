"""Replay complete reference results on pinned Marten. Use OPAL_BIN for A/B runs."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from lsp_client import Client, REPO, pos, uri_for

ROOT = Path(REPO) / "tools/external/marten"
REV = "9c29576b0259e39940017aace50ba1fcbdea5938"
PATH = str(ROOT / "src/marten/http/request.cr")
METHOD = "textDocument/references"
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--matrix", action="store_true", help="Include diagnostics and warm-up on/off")
parser.add_argument("--headers-first", action="store_true", help="Reverse the order of the two method targets")
args = parser.parse_args()
if subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip() != REV:
    sys.exit(f"Expected Marten {REV}. Check tools/bench/external.sh")
specs = sorted((ROOT / "spec/marten").rglob("*_spec.cr"))[:100]
if len(specs) != 100:
    sys.exit("Expected 100 Marten specs")
expected = {}


def parameters(text, target):
    needle, shift = {"method": ("def method : String", 4), "headers": ("def headers : Headers", 4),
                     "Request": ("class Request", 6)}[target]
    return {**Client.at(PATH, *pos(text, needle, shift)), "context": {"includeDeclaration": True}}


def search(client, text, target, stage, queued=False):
    params = parameters(text, target)
    start = time.monotonic()
    jobs = []
    if queued:
        jobs = [client.send_request("workspace/symbol", {"query": q}) for q in ("req", "requ", "request")]
    msg, elapsed = client.request_raw(METHOD, params, timeout=30)
    wall = (time.monotonic() - start) * 1000
    for job in jobs:
        client.wait(job)
    if "error" in msg or not msg.get("result"):
        raise RuntimeError(f"{target} {stage}: {msg}")
    locations = msg["result"]
    normalized = sorted(json.dumps(x, sort_keys=True).replace(uri_for(str(ROOT)), "") for x in locations)
    if expected.setdefault(target, normalized) != normalized:
        raise RuntimeError(f"reference mismatch at {stage} for {target}")
    stats = client.request("opal/perfStats", {})
    event = next(e for e in reversed(stats["slow_requests"]) if e["method"] == METHOD)
    print(json.dumps(dict(stage=stage, target=target, count=len(locations),
                          digest=hashlib.sha256(json.dumps(normalized).encode()).hexdigest(),
                          ms=round(elapsed, 2), wall_ms=round(wall, 2), server=event)), flush=True)


def replay(diagnostics, warmup):
    client = Client(str(ROOT), env={"OPAL_SLOW_MS": "0"}, init_options={
        "diagnostics": {"enabled": diagnostics}, "warmup": {"enabled": warmup}})
    try:
        text = client.open(PATH)
        client.request("textDocument/documentSymbol", {"textDocument": {"uri": uri_for(PATH)}})
        for spec in specs:
            client.open(str(spec))
            client.request("textDocument/hover", client.at(str(spec), 2, 2))
        start = time.monotonic()
        samples = []
        if warmup:
            while True:
                progress = client.request("opal/perfStats", {})["warmup"]
                samples.append(progress["bodies"])
                if progress["done"]:
                    break
                if time.monotonic() - start > 90:
                    raise TimeoutError("warm-up exceeded 90 s")
                time.sleep(1)
        stats = client.request("opal/perfStats", {})["warmup"]
        print(json.dumps(dict(diagnostics=diagnostics, warmup=warmup, wait=round(time.monotonic() - start, 2), samples=samples,
                              progress={k: v for k, v in stats.items() if isinstance(v, (int, bool))})), flush=True)
        targets = ("headers", "method") if args.headers_first else ("method", "headers")
        for target in (*targets, "Request"):
            search(client, text, target, "first")
            search(client, text, target, "repeat")
        edited = text.replace("@request.method.upcase", "@request.method.downcase", 1)
        if edited == text:
            raise RuntimeError("Marten edit anchor changed")
        for stage, source in (("edited", edited), ("reverted", text)):
            client.change(PATH, source)
            search(client, source, "method", stage)
        search(client, text, "method", "queued", queued=True)
    finally:
        client.close()


def cancellation():
    client = Client(str(ROOT), init_options={"diagnostics": {"enabled": False}})
    try:
        text = client.open(PATH)
        client.request("textDocument/documentSymbol", {"textDocument": {"uri": uri_for(PATH)}})
        rid = client.send_request(METHOD, parameters(text, "method"))
        time.sleep(0.02)
        start = time.monotonic()
        client.cancel(rid)
        msg, _ = client.wait(rid, timeout=30)
        if msg.get("error", {}).get("code") != -32800:
            raise RuntimeError("cold search was not cancelled")
        print(json.dumps(dict(cancel_ms=round((time.monotonic() - start) * 1000, 2))))
    finally:
        client.close()


replay(False, False)
if args.matrix:
    cancellation()
    for config in [(True, False), (False, True), (True, True)]:
        replay(*config)
