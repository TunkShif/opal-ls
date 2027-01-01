"""Replay unsaved declaration edits on Marten, including two reads per edit."""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from lsp_client import Client, REPO, uri_for

root = Path(REPO) / "tools/external/marten"
revision = "9c29576b0259e39940017aace50ba1fcbdea5938"
path = str(root / "src/marten.cr")
doc = {"uri": uri_for(path)}
options = {"diagnostics": {"enabled": True, "debounceMs": 150},
           "warmup": {"enabled": False}, "inlayHints": {"enabled": True}}


def builds(client):
    return client.request("opal/perfStats", {})["indexes"][0]["rebuilds"]


def wait_for_clear(client, start):
    cleared = client.wait_notification("textDocument/publishDiagnostics",
        lambda p: p.get("version") == 3 and p.get("uri") == doc["uri"] and not p["diagnostics"],
        timeout=3)
    return round((time.monotonic() - start) * 1000, 1) if cleared else None


def replay(interval, baseline):
    source = Path(path).read_text() + """
module ConfigProbe
  macro add_env(name)
    def self.{{ name.id }}?
      true
    end
  end
end
ConfigProbe.add_env :"""
    line = source.count("\n")
    hints = {"textDocument": doc, "range": {"start": {"line": 0, "character": 0},
                                         "end": {"line": line, "character": 0}}}
    client = Client(str(root), init_options=options)
    try:
        client.open(path, source + "old")
        client.request("textDocument/inlayHint", hints)
        client.change(path, source)
        errors = client.wait_diagnostics(path, lambda ds: any(d["code"] == "syntax.error" for d in ds))
        if not errors or {d["code"] for d in errors} != {"syntax.error"}:
            raise RuntimeError(f"unexpected diagnostics on partial input: {errors}")
        before = builds(client)
        jobs = []
        # Observe the clear concurrently so it never delays the next edit.
        with ThreadPoolExecutor(max_workers=1) as watcher:
            start = time.monotonic()
            clear = watcher.submit(wait_for_clear, client, start)
            for i in range(1, 13):
                text = source + "a" * i
                client.change(path, text)
                jobs.append(client.send_request("textDocument/inlayHint", hints))
                completion = {"textDocument": doc, "position": {"line": line, "character": len(text.splitlines()[-1])}}
                jobs.append(client.send_request("textDocument/completion", completion))
                if i < 12:
                    time.sleep(max(0, start + interval * i / 1000 - time.monotonic()))
            clear_ms = clear.result()
        replies = [client.wait(job, timeout=30)[0] for job in jobs]
        elapsed = round((time.monotonic() - start) * 1000, 1)
        attempts = builds(client) - before
        counts = Counter(m.get("error", {}).get("code", "ok") for m in replies)
        cancel_ms = None
        if not baseline:
            client.change(path, source + "cancelled")
            rid = client.send_request("textDocument/inlayHint", hints)
            time.sleep(0.04)
            sent = time.monotonic()
            client.cancel(rid)
            cancelled, _ = client.wait(rid, timeout=10)
            cancel_ms = round((time.monotonic() - sent) * 1000, 1)
            if cancelled.get("error", {}).get("code") != -32800:
                raise RuntimeError("cold request did not return RequestCancelled")
            # A second request must acquire the view after cancellation.
            client.request("textDocument/inlayHint", hints)
        print(json.dumps(dict(interval_ms=interval, elapsed_ms=elapsed, clear_ms=clear_ms,
                              builds=attempts, replies=counts, cancel_ms=cancel_ms)), flush=True)
        if any("result" not in m for m in replies[-2:]) or set(counts) - {"ok", -32801}:
            raise RuntimeError("unexpected response or missing final results")
        if not baseline and (clear_ms is None or clear_ms >= 200):
            raise RuntimeError("syntax recovery exceeded 200 ms")
        if not baseline and (attempts > 2 or not counts[-32801]):
            raise RuntimeError("superseded requests still rebuilding")
    finally:
        client.close()

    fresh = Client(str(root), init_options=options)
    try:
        fresh.open(path, text)
        for reply, method, params in zip(replies[-2:], ("inlayHint", "completion"), (hints, completion)):
            if reply["result"] != fresh.request("textDocument/" + method, params):
                raise RuntimeError(f"{method} differs from a fresh session")
    finally:
        fresh.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", action="store_true", help="Report pre-cancellation build counts without enforcing the budget")
    args = parser.parse_args()
    if subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip() != revision:
        sys.exit(f"Expected Marten {revision}. Check tools/bench/external.sh")
    for delay in (25, 100):
        replay(delay, args.baseline)
