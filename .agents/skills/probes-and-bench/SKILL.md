---
name: probes-and-bench
description: >-
  Runs Opal inference regression diffs, Crystal book/macro parity checks,
  memory/latency probes, and Marten soak/sweep/warm benchmarks. Use when
  changing type inference, macro evaluation, caching, indexing, views, or hot
  paths.
---

# Probes, Regression Diffs & Benchmarks

Use these workflows when modifying inference, macros, caching, indexing, or
performance-sensitive paths. See `tools/README.md` for the full probe catalog
and `docs/dev/development.md#baselines` for reference numbers.

## 1. Inference Regression Diff (Worktree Workflow)

Always compare against the base commit in a separate `git worktree` — never
with `git checkout REV -- src`.

```sh
# Base commit in a worktree:
git worktree add /tmp/opal-base HEAD~1
(cd /tmp/opal-base && make bin/probes/types_dump)
/tmp/opal-base/bin/probes/types_dump "$PWD" "$PWD/src" > /tmp/before.txt

# Current working tree:
make bin/probes/types_dump
bin/probes/types_dump "$PWD" "$PWD/src" > /tmp/after.txt

# Diff (any local going from known -> unknown is a regression):
python3 tools/probes/types_diff.py /tmp/before.txt /tmp/after.txt
git worktree remove /tmp/opal-base
```

Repeat with the stdlib path (`crystal env CRYSTAL_PATH`) as `PREFIX` for broader
inference changes. Rebuild probe binaries after source changes before comparing.

## 2. Language & Macro Parity

- **Crystal book type parity** (run alongside `types_diff.py` after inference changes):
  ```sh
  make bin/probes/type_marks && python3 tools/probes/book_diff.py
  ```
  Prints only per-file counts when there are zero mismatches.
- **Macro parity** (after macro evaluator or declaration-expansion changes):
  ```sh
  make macro-parity
  ```

## 3. Large-Project & Hot-Path Benchmarks

Always build the optimised binary first (`make release`); `make spec` overwrites
`bin/opal` with a debug build.

```sh
make release
tools/bench/external.sh            # once: clones Marten into tools/external/
python3 tools/bench/soak.py        # views, jobs, references, memory (prints EXIT ok/FAIL)
python3 tools/bench/sweep.py       # random-position stability & latency (exit 1 on error/timeout)
python3 tools/bench/warm.py        # cache, indexing, warm-up criteria
python3 tools/bench/session_bench.py --json /tmp/session.json  # 8-phase interactive session
```

Targeted probes (`make probes` builds all into `bin/probes/`):
- `bin/probes/coverage ROOT PREFIX` — inference coverage & slowest defs
- `bin/probes/completion_bench ROOT FILE [RUNS]` — per-keystroke completion latency
- `bin/probes/startup ROOT [RUNS]` — index load & `DefMap` startup breakdown
- `bin/probes/mem_profile` — per-component memory attribution
- `bin/probes/grammar_bench` — parser throughput & incremental edit latency

## 4. Measurement Caveats (especially macOS)

- On macOS, compare **physical footprint** (`footprint -p`), not RSS (`docs/dev/gotchas.md#macos`).
- A newly linked binary's first launch pays an endpoint-agent/OS cold tax
  (~0.5 s). Compare builds interleaved (`A, B, A, B`), never a cold launch
  against a warm one.
- `soak.py` and `sweep.py` measure cold indexing unless configured otherwise;
  pass `OPAL_ARGS=--no-cache` to measure uncached parsing.
