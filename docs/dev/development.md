# Development

> **Note:** This project was formerly known as `clear-ls` (repository: `opal-ls`). Historical documents under `docs/archive/`, `docs/dev/macro-diff.md`, and earlier GitHub issues keep the original name for historical context.

## Setup

Crystal 1.22 (1.21.0 crashed at startup), a C compiler, `git`, `make`;
Neovim ≥ 0.11 and Python ≥ 3.14 (tested on 3.15) for the checks in
`tools/`. Linux and macOS
(Homebrew Crystal) both work with the same commands; the `tree-sitter`
CLI for `make grammar-check` is `brew install tree-sitter-cli` there.

```sh
make && make spec      # all green; ~2 min (`slow` examples run the real compiler and stdlib)
make spec-fast         # without the `slow` tag: ~20 s, of which ~3 s run tests
make verify-static     # Tree-sitter runtime and grammar linked statically
make boundary-check    # core.cr and ide.cr compile without lsp/compiler/cache (incl. -Dwithout_mt)
make format-check      # crystal tool format --check over src, spec, tools
make release           # optimised binary; use it in the editor and for timings
```

The first build after `make distclean` clones Tree-sitter v0.26.9 and
opal's tree-sitter-crystal (`GRAMMAR_REPO` at `GRAMMAR_REV`: the fork
`TunkShif/tree-sitter-crystal` on GitHub) into `vendor/` (gitignored) and
installs the shard into `lib/`. After a `GRAMMAR_REV` bump, `make
grammar-update`; grammar workflow in
[tree-sitter-grammar-notes.md](tree-sitter-grammar-notes.md#changing-the-grammar).

### Getting back in

```sh
git log --oneline | head -3
tools/bench/external.sh       # Marten for soak.py / sweep.py
crystal --version             # 1.22.x
make && make spec             # all green
make verify-static
make release && make lsp-check && make nvim-check
python3 tools/bench/warm.py   # warm-start criteria on Marten
bin/opal settings-doc > docs/settings.md   # after changing settings.cr
```

Then read [architecture.md](architecture.md) for the code map and
[gotchas.md](gotchas.md) before touching an area.

## Workflow

Every change starts from a [GitHub issue](https://github.com/TunkShif/opal-ls/issues):

1. **File or pick an issue.** Use the `bug` template for defects (a
   minimal repro, and the environment: opal version or commit,
   Crystal version, OS, editor; expected vs actual behaviour),
   `enhancement` for features, or `question` for design decisions —
   those must be settled in the issue before implementing.
2. **Before code:** measure or probe what is involved, then post the
   plan (the steps) as a comment on the issue. For bug fixes and
   Crystal semantic conformance work, do **not** stop at a point-patch
   for the reported snippet: inspect the installed Crystal compiler
   (`crystal env CRYSTAL_PATH` → `compiler/crystal/semantic/`) and run
   the two-level zoom-out check (intra-construct matrix + sibling
   constructs in the same language family, e.g. `#63` `private` →
   `#92` `protected`, `#50` type-parameter scoping). Full runbook:
   [investigate-issue](../../.agents/skills/investigate-issue/SKILL.md).
3. **Each step is one commit.** Use conventional commits: a short subject,
   and a body that says *why* (e.g. `feat(lsp): async compiler
   diagnostics`). Reference the issue in the body (`Refs #N`; the
   finishing commit `Fixes #N`). Run `make format` before committing;
   `make format-check` passes on every commit
   ([Formatting](#formatting)).
4. **Verify end to end** before closing: `make spec`, `make lsp-check`,
   and `make nvim-check`. Add tests in the layers that fit the change
   ([Tests](#tests)) so the full semantic matrix for the fixed category
   is covered—not every change needs new cases in all layers, and
   `tools/nvim/` is reserved for real Neovim client APIs (completion/
   snippet insertion, `apply_workspace_edit`, insert-mode autotrigger,
   or `LspProgress`).
5. **Bump the version** with the change that needs it
   ([Versions](#versions)).
6. **After the change:** update `docs/features.md` and the README
   feature table if a user-visible capability changed,
   `docs/limitations.md` / [architecture.md](architecture.md#known-limitations)
   for limitations, and record new pitfalls in [gotchas.md](gotchas.md)
   and structural changes in [architecture.md](architecture.md). Close
   the issue with a short summary comment (what changed, measurements,
   version).
7. Don't push.

(The pre-issue, phase-based process is in
[archive/roadmap.md](../archive/roadmap.md), kept for history.)

## Formatting

Crystal code is formatted with `crystal tool format` (the toolchain's
formatter, no options). `make format` rewrites, `make format-check`
fails on any unformatted file; it covers `src/`, `spec/`,
`tools/build/gen_syntax.cr` and `tools/probes/` (`FORMAT_PATHS` in the
Makefile). Generated `kinds.cr` comes out formatted. Not formatted:
`tools/fixtures/` (editor test inputs whose lines and columns the
checks depend on) and `tools/external/` (third-party code).

- Format in the same commit as the change; don't mix unrelated
  reformatting into a feature commit.
- Alignment the formatter produces (hash `=>`, constant `=`, trailing
  comments) is kept, not hand-tuned back.
- A Crystal snippet inside a spec string is test input, not code: the
  formatter leaves string contents alone.

## Versions

`Opal::VERSION` (`src/opal/version.cr`) and `shard.yml`'s
`version` stay equal. The version is reported in `serverInfo` and by
`opal version`. It is also part of the persistent cache's build key
([persistent-cache.md](design/persistent-cache.md#invalidation-key)), so
a wrong version can make a new binary read caches written by an old one.

While pre-1.0, `0.<minor>.<patch>`:

- **Minor** = user-visible features or behaviour changes: set in the
  commit that lands the change (`chore: release 0.N.0`), patch reset to 0.
- **Patch** = fixes. Also bumped in any commit that changes what is
  cached or how it is read: item lowering (`src/opal/items/`), the
  grammar pin, the cache codec, the stable hash, or the compiler facts
  exporter. The bump goes in the same commit as the change.
- Bumping the cache `SCHEMA` (format change) also bumps the patch.

## Tests

Where to put a new test (three complementary layers):

| Layer | Command | When to add a test here |
|---|---|---|
| **Unit & feature specs** (`spec/`) | `make spec` / `make spec-fast` | Every bug fix or feature: fast in-process white-box specs via `FeatureClient` (fake prelude by default). |
| **Black-box stdio suite** (`tools/lsp_suite/`) | `make lsp-check` | User-visible LSP features, Crystal semantics against the real stdlib + prelude, protocol behavior, and portable cross-server checks (`opal`, `marmennill`, `microlite`, `crystalline`). |
| **Headless Neovim E2E** (`tools/nvim/`) | `make nvim-check` | Real-editor client behavior only: `vim.lsp.completion` conversion & `vim.snippet` expansion, `apply_workspace_edit`, insert-mode autotrigger, `LspProgress`, multi-root folder UI, diagnostics reload, or macOS `/var` symlink URI handling. |

Avoid adding pure JSON-RPC `request_sync` hover/definition/completion checks to `tools/nvim/`; put those in `tools/lsp_suite/` so they run faster without Neovim debounce overhead and work across all Crystal LSP profiles.

Pick the layers that fit the change (do not force every fix into every suite), and cover the complete Crystal semantic matrix across the chosen layers. Full layer-selection, spec-authoring, and compiling `lsp_suite` fixture rules live in [add-tests](../../.agents/skills/add-tests/SKILL.md).

Layout:

- **Unit specs** mirror `src/opal/`: `src/opal/ide/block_form.cr`
  is tested in `spec/ide/block_form_spec.cr`.
- **Feature specs** in `spec/features/` drive the server end to end
  through `FeatureClient` (`spec/support/feature_client.cr`) using the
  fake stdlib from `spec/support/prelude.cr` (`PRELUDE` / `PRELUDE_FILES`):
  one file per editor feature (`hover_spec.cr`, `completion_spec.cr`,
  `definition_spec.cr`, `references_spec.cr`, …), topic files where one
  fixture spans several features (`annotations_spec.cr`,
  `c_bindings_spec.cr`, `type_params_spec.cr`, `aliases_spec.cr`, …),
  and server-level specs (`cache_spec.cr`, `multi_root_spec.cr`,
  `jobs_spec.cr`, `compiler_spec.cr`, `compiler_facts_spec.cr`).
- **Shared helpers** live in `spec/support/` (`FeatureClient`,
  `fixtures.cr`). Property tests cover incremental reparse vs fresh
  parse (600 random edits) and `LineIndex` round-trips.

## Tools

See [tools/README.md](../../tools/README.md) for the full probe and
benchmark catalog, and
[probes-and-bench](../../.agents/skills/probes-and-bench/SKILL.md) for
the worktree `types_diff.py` inference regression workflow,
`book_diff.py` / `make macro-parity` parity checks, and Marten
`soak.py` / `sweep.py` / `warm.py` runs.

## Ad-hoc scripts

Throwaway scripts in the repo root named `*_tmp.cr` are gitignored:

```sh
CRYSTAL_CACHE_DIR=$PWD/.crystal-cache PKG_CONFIG_PATH=$PWD/build/pkgconfig \
  crystal run -Dcrystal_tree_sitter_no_init x_tmp.cr
```

A script that turns out useful moves to `tools/probes/` with a usage
header (it then builds with `make probes`).

## Baselines

Release build, this repository; compare against these when changing hot
paths. Per-phase numbers from earlier work are in
[archive/roadmap.md](../archive/roadmap.md).

| What | Value |
|---|---|
| Startup index | cold 0.4–0.63 s (≈490 files: prelude closure + shards + workspace); warm from the cache: Marten 0.21–0.24 s to the first answer (`tools/bench/warm.py`, Phase 15) |
| Stdlib | 1646 files parse in 2.3 s single-thread; items 0.35 s; 15k defs to HIR 0.33 s |
| Inference coverage (`coverage`) | ~94% this repo, ~72% stdlib; repo defs 0.75 s cold, stdlib sample 3.4 s; worst stdlib def ~70 ms cold |
| Completion / hover | 1–3 ms / 0.1–0.3 ms warm; semantic tokens ~4 ms on a 520-line file |
| Compiler check | ~1.9 s this repo, ~0.7 s small project; hover during a check: median 0.2 ms |
| DefMap rebuild | ~4 ms; with compiler facts 5–7 ms |
| Grammar (`make grammar-check`, `grammar-check-ext`) | 1645/1646 stdlib files parse cleanly (Phase 19; 1635 before); external set (`lib/`, Marten, Athena) 2068/2068 |
| Spec suite (`make spec`) | 502 examples, ~1.7–2 min (Phase 13 case fixtures run the real compiler, the stdlib require round trip) |
| Block form round trip (full stdlib) | 5195 blocks: 5109 convert, 86 refused, ~4 min with `BLOCK_FILES=9999 BLOCKS_PER_FILE=9999` |
| Book parity (`tools/probes/book_diff.py`) | 565 markers: 540 match, 25 accepted, 0 mismatches |
| Marten soak (`tools/bench/soak.py`) | index 0.82–0.90 s cold (`OPAL_ARGS=--no-cache`) / ~130 MB RSS; 100 specs + 10 searches 234–261 MB; hover p99 during a search 38–80 ms |
| Marten warm-up (`tools/bench/warm.py`) | ~7.5 s idle, RSS 300–318 MB; first references after it 88 ms (cold 1.3 s, warm 36–44 ms) |
| Marten sweep (`tools/bench/sweep.py`, 120 s) | 64,696 requests, 0 errors, 1 answer over 300 ms (hover at `template/tag/super.cr:23`, 0.6–0.9 s) |
| Startup probe, Marten (`bin/probes/startup`) | load median ~780 ms uncached (700–920), 390–800 ms from the global cache; `detect` 17–44 ms (Phase 15: both commands at once) |

The numbers above are Linux (AMD EPYC 7K62, 16 cores / 32 threads).
macOS, Apple M3 Pro (6 performance + 6 efficiency cores), end of Phase
15, same tools (memory is physical footprint, RSS in parentheses;
see [gotchas.md](gotchas.md#macos) before comparing):

| What | Value |
|---|---|
| Stdlib | 1646 files parse in 0.43–0.44 s single-thread (~21.2 MB/s raw, ~20.7 MB/s `Syntax::Parser` via `bin/probes/grammar_bench`, #88; was 0.48–0.50 s before) |
| Inference coverage (`coverage`) | this repo 0.47 s, stdlib 1.25 s |
| Compiler check | 0.93 s this repo |
| Startup probe, Marten | load 350–480 ms (4–12 workers within noise), `detect` 18–20 ms |
| Marten soak (`--no-cache`) | index ~0.5 s (a new binary's first run ~1.2 s), 102 MB (151 MB); 100 specs + 10 searches 224–228 MB (274–278 MB); hover p99 during a search 43 ms |
| Marten `warm.py` | warm start 174–237 ms; warm-up ~5.6 s, 295 MB (302 MB); first references after it 48 ms (cold 787 ms, warm 17–20 ms) |
| Marten sweep (60 s) | 64,696 requests, 0 errors, 0 answers over 300 ms |
| Spec suite | 502 examples, ~50 s |
