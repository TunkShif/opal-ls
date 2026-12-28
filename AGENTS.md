# Opal Agent Guidelines

Opal is a Crystal semantic front-end and LSP server written in Crystal, built on a statically linked vendored `tree-sitter-crystal`.

## Hard Invariants

- **Never guess Crystal semantics.** Inspect the installed Crystal compiler source under `crystal env CRYSTAL_PATH` (`compiler/crystal/semantic/`, `compiler/crystal/macros/`) and probe edge cases with `crystal run --no-codegen` or `crystal eval`.
- **No point-patches.** Before coding a bug fix or semantic feature, run the two-level zoom-out check (intra-construct matrix + sibling constructs in the same language family).
- **Ad-hoc `crystal` commands need repo env vars:**
  `CRYSTAL_CACHE_DIR=$PWD/.crystal-cache PKG_CONFIG_PATH=$PWD/build/pkgconfig`
  Otherwise Homebrew links dynamic `libtree-sitter` instead of the vendored static archive (`make verify-static` checks this).
- **Release binary for timings and black-box suites:** `make spec` rebuilds debug `bin/opal`; run `make release` before `make lsp-check`, `make nvim-check`, or benchmarks.
- **Keep versions and settings docs in sync:** `Opal::VERSION` (`src/opal/version.cr`), `shard.yml`, and `editors/vscode/package*.json` must stay equal (use `make version-sync` / `make version-check`) (and bump patch when item lowering, grammar pin, cache codec/schema, stable hash, or compiler facts exporter change). After changing `settings.cr`, rebuild `bin/opal` and run `bin/opal settings-doc > docs/settings.md`.
- **Key runtime pitfalls:**
  - Never `Path#normalize` `CRYSTAL_PATH` (breaks `..` identity matching on Homebrew stdlib).
  - Omit optional LSP JSON fields; never emit `null` (breaks Neovim completion).
  - Dispose transient `Syntax::Tree` instances (`Syntax::Parser.with_tree` / `#dispose`) and borrow pooled parsers (`Syntax::Parser.borrow`).
  - Keep `Types::Infer` transient (cache `Types::InferResult`); `Cooperative` checkpoints must raise `Cooperative::Abort`, never `Fiber.yield`.
  - Never use `lib` or `out` as Crystal local/param names (reserved words).
- **Git & formatting:** Commit incrementally as you develop — make one small, self-contained conventional commit per meaningful step (verified with `make format-check` and targeted tests) whose body explains *why* (`Refs #N` / `Fixes #N`). **Never push.**

## Where to Look Next

| Task | Load / Read |
|---|---|
| Investigating a bug or planning a semantic feature | Skill `.agents/skills/investigate-issue/SKILL.md` |
| Choosing test layers and writing specs / `lsp_suite` cases | Skill `.agents/skills/add-tests/SKILL.md` |
| Inference regression diffs, parity checks, perf benchmarks | Skill `.agents/skills/probes-and-bench/SKILL.md` |
| Code map, pipeline stages, known limitations | `docs/dev/architecture.md` (read relevant section) |
| Subsystem pitfalls (read before touching an area) | `docs/dev/gotchas.md` (jump to matching `#section`) |
| Tree-sitter grammar changes & CST recovery quirks | `docs/dev/tree-sitter-grammar-notes.md` |
| Setup, versioning policy, baselines | `docs/dev/development.md` |
