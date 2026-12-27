---
name: add-tests
description: >-
  Selects appropriate test layers and writes complete Crystal semantic test
  coverage across Opal's unit specs, feature specs, lsp_suite scenarios, and
  headless Neovim E2E checks. Use when adding tests for a bug fix, semantic
  feature, or coverage audit.
---

# Add Tests & Semantic Matrix Coverage

Select the test layers that fit the change without forcing every fix into every
suite, while ensuring the chosen layers cover the full Crystal semantic matrix
verified against the compiler.

## 1. Choose the Right Layers

| Layer | Command | Add tests here when |
|---|---|---|
| **Unit specs** (`spec/<area>/*_spec.cr`) | `make spec-fast` | Every parser, lowering, `DefMap`, `DeclHost`, `Infer`, `CallResolver`, or IDE helper change. Mirrors `src/opal/`. |
| **Feature specs** (`spec/features/*_spec.cr`) | `make spec-fast` | End-to-end LSP behaviour via `FeatureClient` with fake `PRELUDE_FILES` (hover, completion, definition, references, rename, inlay hints, etc.). |
| **Black-box stdio suite** (`tools/lsp_suite/`) | `make lsp-check` | User-visible Crystal semantics against the **real stdlib + prelude**, protocol behaviour, and portable cross-server checks. |
| **Headless Neovim E2E** (`tools/nvim/`) | `make nvim-check` | **Only** real Neovim client APIs: `vim.lsp.completion` / `vim.snippet` expansion, `apply_workspace_edit`, insert-mode autotrigger, `LspProgress`, multi-root UI, diagnostics reload, macOS `/var` symlink URIs. |

Never add pure JSON-RPC `request_sync` hover/definition/completion checks to
`tools/nvim/` — put them in `tools/lsp_suite/`.

## 2. Cover the Complete Semantic Matrix

Do not test only the single repro snippet from the issue. Enumerate and assert:
- Positive cases across all relevant declaration and receiver forms
- Negative / rejection cases (invalid qualified lookups, hidden receivers,
  cross-file isolation, arity/type mismatches)
- Inheritance / `include` / `extend` / cross-file boundaries
- Real-stdlib interactions in `tools/lsp_suite/` when fake prelude stubs could
  hide stdlib declarations (e.g. `Hash`, `Enumerable`, `Tuple`, `NamedTuple`)

## 3. Authoring Rules

### Unit & Feature Specs (`spec/`)
- Put feature tests in the feature's file (`hover_spec.cr`, `completion_spec.cr`,
  `definition_spec.cr`, `references_spec.cr`, …); use topic files only when one
  fixture is exercised across several features.
- `describe` names the feature/behaviour; `it` states what the user sees. No
  issue or plan codes in names (use comments like `# Regression coverage for #N`).
- Top-level helpers and constants in a spec file must be `private` (every spec
  compiles into one binary); shared helpers live in `spec/support/` without
  `private`.
- Each file must run standalone with repo env vars:
  ```sh
  CRYSTAL_CACHE_DIR=$PWD/.crystal-cache PKG_CONFIG_PATH=$PWD/build/pkgconfig \
    crystal spec -Dcrystal_tree_sitter_no_init spec/features/hover_spec.cr
  ```
- Default to `PRELUDE_FILES`. Use `real_stdlib: true` or `compiler: {enabled: true}`
  only when the fake prelude cannot demonstrate the behaviour, and comment why.
- Tag examples taking >0.5 s with `tags: "slow"`.
- End hover type assertions with `\n` (e.g. `"a : Int32\n"`) so unions like
  `Int32 | Float64` don't false-match.

### Black-Box `lsp_suite` (`tools/lsp_suite/`)
- Fixtures live under `tools/fixtures/conformance_semantics/<name>/` and
  manifests under `tools/lsp_suite/scenarios/<name>.toml`.
- **Saved fixtures must compile cleanly with Crystal** (except intentionally
  broken syntax suites like `uncompilable_project`):
  ```sh
  crystal build --no-codegen tools/fixtures/conformance_semantics/<name>/src/app.cr
  ```
- Test invalid or half-typed states via `edit_line` scratch comments (e.g.
  `# scratch_vis`), then restore the scratch line afterward.
- Align `# ^` inline annotation carets squarely under the target token column
  (`tools/lsp_suite/annotated.py`).
- Run targeted suites with `--strict` before running the full suite:
  ```sh
  make release
  python3 tools/lsp_suite/cli.py --server opal --only <suite> --strict -v
  make lsp-check
  ```

## 4. Verification Checklist

1. `make format && make format-check`
2. Targeted `crystal spec` on modified spec files, then `make spec-fast` (or `make spec`)
3. `crystal build --no-codegen` on any modified/new `tools/fixtures/conformance_semantics/` entry file
4. `make release && python3 tools/lsp_suite/cli.py --server opal --only <suites> --strict -v` and `make lsp-check`
5. `make nvim-check` when editor/client-visible behaviour changed
