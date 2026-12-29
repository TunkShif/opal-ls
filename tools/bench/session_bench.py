#!/usr/bin/env python3
"""Interactive editor session benchmark for opal memory and latency.

    python3 tools/bench/session_bench.py [--root DIR] [--warmup on|off] [--cache warm|cold|off]
                                         [--edits N] [--churn N] [--json OUT]
    python3 tools/bench/session_bench.py --compare BEFORE.json AFTER.json

Drives bin/opal (or OPAL_BIN) through 8 realistic editor phases and
queries `opal/memoryStats` after each phase so OS RSS/footprint, Boehm GC
heap/live/free, libc malloc uordblks/fordblks, live Syntax::Tree count, and
internal cache cardinalities are attributed side-by-side.
"""
from pathlib import Path
import argparse
import glob
import json
import os
import re
import shutil
import sys
import tempfile
import time
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from lsp_client import Client, percentile, REPO


def mb(n):
    return round((n or 0) / (1024 * 1024), 1)


def os_primary_bytes(os_stats):
    if os_stats.get("platform") == "darwin":
        return os_stats.get("phys_footprint_bytes", 0)
    return os_stats.get("rss_bytes", 0)


def summarize_stats(st):
    os_s = st.get("os", {})
    gc_s = st.get("gc", {})
    libc_s = st.get("libc", {})
    vfs = st.get("vfs", {})
    bc = st.get("body_cache", {})
    typings = st.get("typings", {})
    t_entries = typings.get("entries", [])
    results_total = sum(e.get("results_total", 0) for e in t_entries)
    results_stale = sum(e.get("results_stale", 0) for e in t_entries)
    summaries = sum(e.get("summaries_cached", 0) for e in t_entries)
    call_facts_bodies = sum(e.get("call_facts_bodies", 0) for e in t_entries)
    idx_views = {}
    pack_bytes = 0
    for idx in st.get("indexes", []):
        for k, v in idx.get("view_stats", {}).items():
            idx_views[k] = idx_views.get(k, 0) + v
        sc = idx.get("store_cache") or {}
        lc = idx.get("local_cache") or {}
        pack_bytes += sc.get("packs_bytes", 0) + sc.get("expansion_packs_bytes", 0)
        pack_bytes += lc.get("items_pack_bytes", 0) + lc.get("dirs_pack_bytes", 0)
    return {
        "os_mb": mb(os_primary_bytes(os_s)),
        "rss_anon_mb": mb(os_s.get("rss_anon_bytes", os_s.get("resident_size_bytes", 0))),
        "gc_heap_mb": mb(gc_s.get("heap_size", 0)),
        "gc_live_mb": mb(gc_s.get("live_bytes", 0)),
        "gc_free_mb": mb(gc_s.get("free_bytes", 0)),
        "libc_used_mb": mb(libc_s.get("uordblks", libc_s.get("size_in_use", 0))),
        "libc_free_mb": mb(libc_s.get("fordblks", 0)),
        "trees_live": st.get("trees_live", 0),
        "vfs_open": vfs.get("open_overlays", 0),
        "vfs_disk": vfs.get("disk_loaded", 0),
        "vfs_disk_cache": vfs.get("disk_cache", 0),
        "vfs_line_idx": vfs.get("line_indexes", 0),
        "views": idx_views,
        "views_total": sum(idx_views.values()),
        "typings": typings.get("count", 0),
        "results_total": results_total,
        "results_stale": results_stale,
        "summaries": summaries,
        "call_facts_bodies": call_facts_bodies,
        "body_cache_files": bc.get("files", 0),
        "body_cache_bodies": bc.get("bodies", 0),
        "pack_mb": mb(pack_bytes),
    }


def pick_files(root):
    def find(pattern, limit):
        out = []
        for p in sorted(glob.glob(os.path.join(root, pattern), recursive=True)):
            rel = os.path.relpath(p, root)
            if "/fixtures/" in "/" + rel or "/vendor/" in "/" + rel or "/lib/" in "/" + rel:
                continue
            out.append(p)
        # Prefer larger files so features exercise real bodies.
        out.sort(key=lambda p: -os.path.getsize(p))
        return out[:limit]

    src_files = find("src/**/*.cr", 8)
    spec_files = find("spec/**/*_spec.cr", 6)
    other_files = []
    for sub in ("tools/probes/*.cr", "tools/*.cr", "scripts/**/*.cr"):
        other_files.extend(find(sub, 4))
    all_src = sorted(
        p for p in glob.glob(os.path.join(root, "src/**/*.cr"), recursive=True)
        if os.path.isfile(p)
    )
    return src_files, spec_files, other_files[:4], all_src


def _scan_def_header_end(lines, start_idx, col):
    """Returns (header_end_idx, single_line) for a `def` starting at start_idx."""
    depth = 0
    in_str = None
    i = start_idx
    n = len(lines)
    while i < n:
        line = lines[i]
        c = col if i == start_idx else 0
        line_len = len(line)
        code_after_close = []
        while c < line_len:
            ch = line[c]
            if in_str is not None:
                if ch == "\\" and c + 1 < line_len:
                    c += 2
                    continue
                if ch == in_str:
                    in_str = None
                c += 1
                continue
            if ch == "#":
                break
            if ch in ('"', "'"):
                # Avoid mistaking char literal / symbol / type-var apostrophe unless closing exists;
                # simple quoted string tracking is sufficient for Crystal parameter defaults.
                in_str = ch
                c += 1
                continue
            if ch in "([{":
                depth += 1
            elif ch in ")]}":
                depth = max(0, depth - 1)
            elif depth == 0:
                code_after_close.append(ch)
            c += 1
        in_str = None
        if depth == 0:
            tail = "".join(code_after_close).strip()
            # Line continuation in return restriction or params (e.g. trailing `,`, `|`, `\`).
            if tail.endswith((",", "|", "\\")):
                i += 1
                continue
            single_line = bool(re.search(r"(?:^|;)\s*end\s*$", tail))
            return i, single_line
        i += 1
    return None


def find_def_body_line(text):
    """Returns (line_idx, indent, def_line_idx, def_col) for a non-empty plain def body.

    Skips multiline parameter lists, empty defs, single-line defs, abstract defs,
    and defs nested inside `record ... do ... end` or `macro ... end` blocks.
    """
    lines = text.splitlines()
    skip_until_indent = None
    i = 0
    n = len(lines)
    while i < n:
        line = lines[i]
        stripped = line.strip()
        indent_len = len(line) - len(line.lstrip())

        if skip_until_indent is not None:
            if stripped == "end" and indent_len <= skip_until_indent:
                skip_until_indent = None
            i += 1
            continue

        if re.match(r"^(?:(?:private|protected)\s+)?record\b", stripped):
            rec_indent = indent_len
            # Handle both single-line `record Foo, x : Int32 do` and multiline
            # `record Foo,\n  x : Int32 do` blocks.
            k = i
            while k < n:
                ks = lines[k].strip()
                k_indent = len(lines[k]) - len(lines[k].lstrip())
                if k > i and (not ks or (k_indent <= rec_indent and not ks.startswith("#"))):
                    break
                if re.search(r"\bdo(?:\s*\|[^|]*\|)?\s*(?:#.*)?$", ks):
                    skip_until_indent = rec_indent
                    i = k + 1
                    break
                if not ks.endswith(","):
                    break
                k += 1
            if skip_until_indent is not None:
                continue
            i += 1
            continue
        if re.match(r"^(?:(?:private|protected)\s+)?macro\s+", stripped) and not re.search(r";\s*end\s*(?:#.*)?$", stripped):
            skip_until_indent = indent_len
            i += 1
            continue

        m = re.match(r"^(\s*)(?:(?:private|protected)\s+)?def\s+(?:self\.)?([a-z_][A-Za-z0-9_?!]*)", line)
        if not m:
            i += 1
            continue
        base_indent = len(m.group(1))
        name_col = m.start(2)
        header = _scan_def_header_end(lines, i, m.end(2))
        if header is None:
            i += 1
            continue
        header_end, single_line = header
        if single_line:
            i = header_end + 1
            continue

        for j in range(header_end + 1, min(header_end + 16, n)):
            body_line = lines[j]
            b_stripped = body_line.strip()
            if not b_stripped or b_stripped.startswith("#"):
                continue
            if (
                b_stripped == "end"
                or b_stripped.startswith(("end ", "end#", "rescue", "ensure", "else", "{%", "{{"))
            ):
                break
            indent = body_line[:len(body_line) - len(body_line.lstrip())]
            if len(indent) > base_indent:
                return j, indent, i, name_col
            break
        i = header_end + 1
    return None


def find_ident_pos(text, needles):
    lines = text.splitlines()
    for needle in needles:
        for i, line in enumerate(lines):
            idx = line.find(needle)
            if idx != -1:
                return i, idx
    return None


def _agg_update_reasons(perf_stats):
    totals = {}
    rebuilds = 0
    if not isinstance(perf_stats, dict):
        return totals, rebuilds
    for idx in perf_stats.get("indexes", []):
        rebuilds += idx.get("rebuilds", 0)
        for k, v in (idx.get("update_reasons") or {}).items():
            totals[k] = totals.get(k, 0) + v
    return totals, rebuilds


def _diff_edit_loop_perf(before, after):
    b_reasons, b_rebuilds = _agg_update_reasons(before)
    a_reasons, a_rebuilds = _agg_update_reasons(after)
    delta_reasons = {}
    unexpected = {}
    for k, v in a_reasons.items():
        d = v - b_reasons.get(k, 0)
        if d > 0:
            delta_reasons[k] = d
            if k.startswith(("rebuild_", "invalidate_")):
                unexpected[k] = d
    b_restarts = (before or {}).get("warmup", {}).get("restarts", 0)
    a_restarts = (after or {}).get("warmup", {}).get("restarts", 0)
    recent_new = []
    seen = set()
    for idx in (before or {}).get("indexes", []):
        for ev in idx.get("recent_invalidations") or []:
            seen.add((ev.get("timestamp_ms"), ev.get("file"), ev.get("reason"), ev.get("detail")))
    for idx in (after or {}).get("indexes", []):
        for ev in idx.get("recent_invalidations") or []:
            key = (ev.get("timestamp_ms"), ev.get("file"), ev.get("reason"), ev.get("detail"))
            if key not in seen:
                recent_new.append(ev)
    return {
        "rebuilds_delta": a_rebuilds - b_rebuilds,
        "warmup_restarts_delta": a_restarts - b_restarts,
        "update_reasons": delta_reasons,
        "unexpected_rebuilds": unexpected,
        "recent_invalidations": recent_new,
    }


def record_latency(lat, method, ms):
    lat.setdefault(method, []).append(ms)


def timed_request(c, lat, method, params, timeout=180):
    t0 = time.perf_counter()
    res = c.request(method, params, timeout=timeout)
    ms = (time.perf_counter() - t0) * 1000.0
    record_latency(lat, method, ms)
    return res, ms


def run_benchmark(args):
    root = os.path.abspath(args.root)
    src_files, spec_files, other_files, all_src = pick_files(root)
    if not src_files:
        sys.exit(f"no src/**/*.cr files found under {root}")

    env_saved = {}
    temp_cache = None
    extra_args = []
    if args.cache == "cold":
        temp_cache = tempfile.mkdtemp(prefix="opal-session-cache-")
        env_saved["OPAL_CACHE_DIR"] = os.environ.get("OPAL_CACHE_DIR")
        os.environ["OPAL_CACHE_DIR"] = temp_cache
    elif args.cache == "off":
        extra_args.append("--no-cache")

    if extra_args:
        env_saved["OPAL_ARGS"] = os.environ.get("OPAL_ARGS")
        prev = os.environ.get("OPAL_ARGS", "").strip()
        os.environ["OPAL_ARGS"] = (prev + " " + " ".join(extra_args)).strip()

    phases = []
    latencies = {}
    c = None
    try:
        t0 = time.perf_counter()
        c = Client(root, init_options={"warmup": {"enabled": args.warmup == "on"}})

        def snapshot(name, extra=None, req_params=None):
            st = c.request("opal/memoryStats", req_params or {}, timeout=120)
            entry = {
                "phase": name,
                "elapsed_s": round(time.perf_counter() - t0, 2),
                "summary": summarize_stats(st),
                "raw": st,
            }
            if extra:
                entry["extra"] = extra
            phases.append(entry)
            return st

        # Phase 1: init_index
        primary = src_files[0]
        primary_text = c.open(primary)
        timed_request(c, latencies, "textDocument/documentSymbol",
                      {"textDocument": {"uri": "file://" + primary}}, timeout=300)
        snapshot("init_index", {"primary": os.path.relpath(primary, root)})

        # Phase 2: warmup_idle
        if args.warmup == "on":
            w0 = time.perf_counter()
            done = False
            while time.perf_counter() - w0 < args.warmup_timeout:
                st = c.request("opal/memoryStats", {}, timeout=120)
                if st.get("warmup", {}).get("done"):
                    done = True
                    break
                time.sleep(0.25)
            snapshot("warmup_idle", {"done": done, "wait_s": round(time.perf_counter() - w0, 2)})

        # Phase 3: multi_view_browse
        opened = [primary]
        opened_texts = {primary: primary_text}
        for group in (src_files[1:4], spec_files[:4], other_files[:4]):
            for p in group:
                if p not in opened_texts:
                    opened_texts[p] = c.open(p)
                    opened.append(p)
                    timed_request(c, latencies, "textDocument/hover", c.at(p, 0, 0))

        # Follow definition into stdlib from opened files to trigger library_view
        stdlib_opened = []
        for p in opened[:6]:
            pos_hit = find_ident_pos(opened_texts[p], ["String", "Array", "Hash", "File", "IO"])
            if not pos_hit:
                continue
            r, _ = timed_request(c, latencies, "textDocument/definition", c.at(p, pos_hit[0], pos_hit[1]))
            locs = r if isinstance(r, list) else ([r] if isinstance(r, dict) and "uri" in r else [])
            for loc in locs[:1]:
                uri = loc.get("uri") or loc.get("targetUri")
                if uri and uri.startswith("file://"):
                    target = uri[len("file://"):]
                    if not target.startswith(root) and target not in opened_texts and os.path.isfile(target):
                        opened_texts[target] = c.open(target)
                        opened.append(target)
                        stdlib_opened.append(target)
                        timed_request(c, latencies, "textDocument/hover", c.at(target, 0, 0))
            if len(stdlib_opened) >= 3:
                break
        snapshot("multi_view_browse", {"opened": len(opened), "stdlib_opened": len(stdlib_opened)})

        # Phase 4: full_file_features
        for p in opened:
            lines = opened_texts[p].count("\n") + 1
            timed_request(c, latencies, "textDocument/semanticTokens/full",
                          {"textDocument": {"uri": "file://" + p}})
            timed_request(c, latencies, "textDocument/inlayHint", {
                "textDocument": {"uri": "file://" + p},
                "range": {"start": {"line": 0, "character": 0}, "end": {"line": lines, "character": 0}},
            })
        snapshot("full_file_features", {"files": len(opened)})

        # Phase 5: edit_loop (body-only incremental edits without rebuilding DefMap)
        edit_file = None
        edit_info = None
        for p in src_files[:4]:
            txt = opened_texts.get(p) or Path(p).read_text(encoding="utf-8")
            info = find_def_body_line(txt)
            if info:
                edit_file = p
                edit_info = info
                if p not in opened_texts:
                    opened_texts[p] = c.open(p)
                    opened.append(p)
                break

        edit_loop_perf = None
        if edit_file and edit_info:
            body_line, indent, def_line, def_col = edit_info
            orig_text = opened_texts[edit_file]
            total_lines = orig_text.count("\n") + 1
            perf_before_edits = None
            try:
                perf_before_edits = c.request("opal/perfStats", {}, timeout=30)
            except Exception:
                pass
            for i in range(args.edits):
                marker = f"{indent}_bench_v = {i} # edit {i}\n"
                if i == 0:
                    # Insert one line before body_line.
                    c.change_edits(edit_file, [{
                        "range": {"start": {"line": body_line, "character": 0},
                                  "end": {"line": body_line, "character": 0}},
                        "text": marker,
                    }])
                elif i % 3 == 0:
                    # Multi-edit batch (3 small edits in one didChange) to stress VFS#change.
                    c.change_edits(edit_file, [
                        {"range": {"start": {"line": body_line, "character": 0},
                                   "end": {"line": body_line + 1, "character": 0}},
                         "text": marker},
                        {"range": {"start": {"line": body_line, "character": len(indent) + 11},
                                   "end": {"line": body_line, "character": len(indent) + 11}},
                         "text": " + 0"},
                        {"range": {"start": {"line": body_line, "character": len(indent) + 11},
                                   "end": {"line": body_line, "character": len(indent) + 15}},
                         "text": ""},
                    ])
                else:
                    c.change_edits(edit_file, [{
                        "range": {"start": {"line": body_line, "character": 0},
                                  "end": {"line": body_line + 1, "character": 0}},
                        "text": marker,
                    }])
                timed_request(c, latencies, "textDocument/inlayHint", {
                    "textDocument": {"uri": "file://" + edit_file},
                    "range": {"start": {"line": max(0, def_line - 2), "character": 0},
                              "end": {"line": min(total_lines, body_line + 30), "character": 0}},
                })
                timed_request(c, latencies, "textDocument/hover", c.at(edit_file, body_line, len(indent) + 2))
                timed_request(c, latencies, "textDocument/completion", c.at(edit_file, body_line, len(indent) + 10))
            # Restore original text.
            c.change(edit_file, orig_text)
            try:
                perf_after_edits = c.request("opal/perfStats", {}, timeout=30)
                edit_loop_perf = _diff_edit_loop_perf(perf_before_edits, perf_after_edits)
            except Exception:
                pass
        edit_extra = {
            "edits": args.edits,
            "file": os.path.relpath(edit_file, root) if edit_file else None,
        }
        if edit_info:
            edit_extra["def_line"] = edit_info[2] + 1
            edit_extra["body_line"] = edit_info[0] + 1
        if edit_loop_perf:
            edit_extra["perf_delta"] = edit_loop_perf
        snapshot("edit_loop", edit_extra)

        # Phase 6: open_close_churn
        churn_candidates = [p for p in all_src if p not in opened_texts][:args.churn]
        for p in churn_candidates:
            txt = c.open(p)
            lines = min(txt.count("\n") + 1, 80)
            timed_request(c, latencies, "textDocument/inlayHint", {
                "textDocument": {"uri": "file://" + p},
                "range": {"start": {"line": 0, "character": 0}, "end": {"line": lines, "character": 0}},
            })
            c.close_doc(p)
        snapshot("open_close_churn", {"files": len(churn_candidates)})

        # Phase 7: references (cold then warm)
        ref_target = None
        if edit_file and edit_info:
            _, _, def_line, def_col = edit_info
            params = {**c.at(edit_file, def_line, def_col), "context": {"includeDeclaration": True}}
            r_cold, cold_ms = timed_request(c, latencies, "textDocument/references", params, timeout=300)
            r_warm, warm_ms = timed_request(c, latencies, "textDocument/references", params, timeout=300)
            ref_target = {
                "file": os.path.relpath(edit_file, root),
                "line": def_line + 1,
                "cold_ms": round(cold_ms, 1),
                "warm_ms": round(warm_ms, 1),
                "hits": len(r_cold) if isinstance(r_cold, list) else -1,
            }
        snapshot("references", ref_target)

        # Phase 8: post_gc_trim
        st_final = snapshot("post_gc_trim", req_params={"gc": True, "trim": True})
        perf_stats = None
        try:
            perf_stats = c.request("opal/perfStats", {}, timeout=30)
        except Exception:
            pass

        latency_summary = {}
        for m, vals in sorted(latencies.items()):
            latency_summary[m] = {
                "n": len(vals),
                "p50_ms": round(percentile(vals, 50), 1),
                "p95_ms": round(percentile(vals, 95), 1),
                "p99_ms": round(percentile(vals, 99), 1),
                "max_ms": round(max(vals), 1),
            }

        report = {
            "meta": {
                "root": root,
                "warmup": args.warmup,
                "cache": args.cache,
                "edits": args.edits,
                "churn": args.churn,
                "platform": sys.platform,
                "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            },
            "phases": phases,
            "latencies": latency_summary,
            "perf_stats": perf_stats,
        }
        print_report(report)
        if args.json:
            os.makedirs(os.path.dirname(os.path.abspath(args.json)), exist_ok=True)
            with open(args.json, "w") as f:
                json.dump(report, f, indent=2)
            print(f"\nSaved JSON report to {args.json}")
        return report
    finally:
        if c:
            c.close()
        for k, v in env_saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        if temp_cache:
            shutil.rmtree(temp_cache, ignore_errors=True)


def print_report(report):
    m = report["meta"]
    print(f"=== session_bench: root={os.path.basename(m['root'])} warmup={m['warmup']} cache={m['cache']} edits={m['edits']} churn={m['churn']} ===")
    hdr = f"{'phase':19} {'t(s)':>5} {'OS':>6} {'GC_hp':>6} {'GC_lv':>6} {'GC_fr':>6} {'C_use':>6} {'C_fr':>6} {'trees':>6} {'vfs(o/d)':>9} {'views':>6} {'typ':>4} {'res(stl)':>10} {'bcache':>7} {'pack':>5}"
    print(hdr)
    print("-" * len(hdr))
    for p in report["phases"]:
        s = p["summary"]
        vfs_str = f"{s['vfs_open']}/{s['vfs_disk']}"
        res_str = f"{s['results_total']}({s['results_stale']})"
        print(
            f"{p['phase']:19} {p['elapsed_s']:5.1f} {s['os_mb']:6.1f} {s['gc_heap_mb']:6.1f} "
            f"{s['gc_live_mb']:6.1f} {s['gc_free_mb']:6.1f} {s['libc_used_mb']:6.1f} {s['libc_free_mb']:6.1f} "
            f"{s['trees_live']:6d} {vfs_str:>9} {s['views_total']:6d} {s['typings']:4d} "
            f"{res_str:>10} {s['body_cache_files']:7d} {s['pack_mb']:5.1f}"
        )

    last = report["phases"][-1]
    views = last["summary"]["views"]
    print(f"\nBuilt views at end: {views}  (summaries={last['summary']['summaries']}, call_facts_bodies={last['summary']['call_facts_bodies']})")

    stages = last["raw"].get("stages")
    if stages:
        print("\nPost-session GC + trim breakdown (MB):")
        for label in ("before", "after_gc", "after_trim"):
            st = stages.get(label)
            if not st:
                continue
            os_mb = mb(os_primary_bytes(st.get("os", {})))
            gc_s = st.get("gc", {})
            libc_s = st.get("libc", {})
            print(
                f"  {label:11} OS={os_mb:6.1f}  GC_heap={mb(gc_s.get('heap_size', 0)):6.1f} "
                f"GC_live={mb(gc_s.get('live_bytes', 0)):6.1f} GC_free={mb(gc_s.get('free_bytes', 0)):6.1f} "
                f"libc_used={mb(libc_s.get('uordblks', libc_s.get('size_in_use', 0))):6.1f} "
                f"libc_free={mb(libc_s.get('fordblks', 0)):6.1f} trees_live={st.get('trees_live', 0)}"
            )

    print("\nRequest latency (ms):")
    print(f"  {'method':34} {'n':>5} {'p50':>7} {'p95':>7} {'p99':>7} {'max':>7}")
    for method, d in report["latencies"].items():
        print(f"  {method:34} {d['n']:5d} {d['p50_ms']:7.1f} {d['p95_ms']:7.1f} {d['p99_ms']:7.1f} {d['max_ms']:7.1f}")
    ps = report.get("perf_stats")
    if isinstance(ps, dict):
        print("\nServer perf stats:")
        if "capturing_names_rebuilds" in ps:
            print(f"  capturing_names_rebuilds={ps['capturing_names_rebuilds']}")
        reasons, total_rebuilds = _agg_update_reasons(ps)
        if reasons or total_rebuilds:
            non_zero = {k: v for k, v in sorted(reasons.items()) if v}
            print(f"  index rebuilds={total_rebuilds}  update_reasons={non_zero}")
        recent = []
        for idx in ps.get("indexes", []):
            recent.extend(idx.get("recent_invalidations") or [])
        if recent:
            print(f"  recent_invalidations ({len(recent)}):")
            for ev in recent[-6:]:
                print(
                    f"    {ev.get('file')}: {ev.get('reason')} "
                    f"(detail={ev.get('detail')}, has_error={ev.get('has_error')})"
                )
        wu = ps.get("warmup")
        if isinstance(wu, dict):
            print(
                f"  warmup: enabled={wu.get('enabled')} done={wu.get('done')} "
                f"bodies={wu.get('bodies')} restarts={wu.get('restarts')} "
                f"aborted_slices={wu.get('aborted_slices')} incomplete={wu.get('incomplete_bodies')}"
            )
        typ = ps.get("typing")
        if isinstance(typ, dict):
            print(
                f"  typing: created={typ.get('created')} discarded={typ.get('discarded')} "
                f"summaries_discarded={typ.get('summaries_discarded')} "
                f"selective_inv={typ.get('selective_invalidations')} "
                f"summaries_inv={typ.get('summaries_invalidated')}"
            )
        slow = ps.get("slow_requests") or []
        if slow:
            top_slow = sorted(slow, key=lambda e: -e.get("total_ms", 0))[:5]
            print(f"  slow_requests ({len(slow)} total, top {len(top_slow)}):")
            for ev in top_slow:
                print(
                    f"    {ev.get('method')}: {ev.get('total_ms')}ms "
                    f"(def_map={ev.get('def_map_ms')} lower={ev.get('lower_ms')} "
                    f"infer={ev.get('infer_ms')} other={ev.get('other_ms')})"
                )

    for p in report["phases"]:
        if p["phase"] == "edit_loop":
            extra = p.get("extra") or {}
            pd = extra.get("perf_delta")
            if isinstance(pd, dict):
                unexp = pd.get("unexpected_rebuilds") or {}
                print(
                    f"\nedit_loop check ({extra.get('file')}:{extra.get('body_line')}): "
                    f"rebuilds_delta={pd.get('rebuilds_delta')} "
                    f"warmup_restarts_delta={pd.get('warmup_restarts_delta')} "
                    f"update_reasons={pd.get('update_reasons')}"
                )
                if unexp or pd.get("rebuilds_delta", 0) > 0:
                    print(f"  WARNING: unexpected DefMap rebuilds during edit_loop: {unexp}")
                    rec = pd.get("recent_invalidations") or []
                    for ev in rec[-6:]:
                        print(
                            f"    {ev.get('file')}: {ev.get('reason')} "
                            f"(detail={ev.get('detail')}, has_error={ev.get('has_error')})"
                        )


def compare_reports(before_path: str, after_path: str) -> None:
    a = json.loads(Path(before_path).read_text(encoding="utf-8"))
    b = json.loads(Path(after_path).read_text(encoding="utf-8"))
    pa = {p["phase"]: p["summary"] for p in a["phases"]}
    pb = {p["phase"]: p["summary"] for p in b["phases"]}
    print(f"=== compare: {before_path} -> {after_path} ===")
    print(f"{'phase':19} {'OS(MB)':>17} {'GC_live(MB)':>17} {'libc_use(MB)':>17} {'trees':>13} {'views':>11} {'res(stl)':>16}")
    for p in b["phases"]:
        name = p["phase"]
        sb = pb[name]
        sa = pa.get(name)
        if not sa:
            continue
        def fmt(k):
            d = sb[k] - sa[k]
            return f"{sa[k]:.1f}->{sb[k]:.1f}({d:+.1f})"
        print(
            f"{name:19} {fmt('os_mb'):>17} {fmt('gc_live_mb'):>17} {fmt('libc_used_mb'):>17} "
            f"{sa['trees_live']}->{sb['trees_live']:>5} "
            f"{sa['views_total']}->{sb['views_total']:>4} "
            f"{sa['results_total']}({sa['results_stale']})->{sb['results_total']}({sb['results_stale']})"
        )
    print("\nLatency p95 diff (ms):")
    for method in sorted(set(a["latencies"]) | set(b["latencies"])):
        la = a["latencies"].get(method)
        lb = b["latencies"].get(method)
        if la and lb:
            d = lb["p95_ms"] - la["p95_ms"]
            print(f"  {method:34} {la['p95_ms']:7.1f} -> {lb['p95_ms']:7.1f} ({d:+.1f})")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=REPO)
    ap.add_argument("--warmup", choices=["on", "off"], default="on")
    ap.add_argument("--cache", choices=["warm", "cold", "off"], default="warm")
    ap.add_argument("--edits", type=int, default=30)
    ap.add_argument("--churn", type=int, default=30)
    ap.add_argument("--warmup-timeout", type=int, default=90)
    ap.add_argument("--json", default=None)
    ap.add_argument("--compare", nargs=2, metavar=("BEFORE", "AFTER"), default=None)
    args = ap.parse_args()
    if args.compare:
        compare_reports(args.compare[0], args.compare[1])
    else:
        run_benchmark(args)


if __name__ == "__main__":
    main()
