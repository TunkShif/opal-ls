# Compiler independence and browser delivery

Native work completed on `dev/next` with the runtime recorder and schema 10.
The browser sections remain planned.

Original execution plan for [#100](https://github.com/TunkShif/opal-ls/issues/100), starting from
`cf2e0d0` on `dev/next`. The native work can proceed independently of the browser SDK.

## Prove the runtime contract first · #82

Start with a release binary and a feature test using the fake executable pattern
in `spec/workspace/project_spec.cr`. Put the recorder first on PATH and exercise
both CRYSTAL and explicit compiler.path overrides. Record cwd and argv atomically
per invocation because discovery runs two jobs concurrently. Return deterministic
discovery and formatter results. Fail the test on any unexpected invocation even
if the server ignores the exit code. Inspect logs after shutdown and verify the
recorder catches an intentionally forbidden build in a harness self-test.

Allow only these argument vectors, with formatting limited to an explicit request.

- `env CRYSTAL_PATH CRYSTAL_VERSION`
- `--version`
- `tool format -`

`compiler/toolchain.cr` currently adds `--no-color`. Remove it to match the
literal contract and cover malformed input. Crystal 1.22.3 gave the same piped
output for both forms on `x=1` and an unfinished `def`. Keep timeout handling.

| Scenario | Positive assertion in addition to the argv check |
| --- | --- |
| Cold start, save, warm restart | Definition and native diagnostics work before and after cache reuse |
| Legacy cache and old settings | A method unique to a seeded facts pack stays absent even with compiler.facts enabled |
| Two roots with distinct entries | Discovery uses each root's cwd, edits and folder removal stay isolated |
| Unsaved edit, macro preview, quick fix | Preview and fixes reflect the overlay, superseded diagnostics never publish |
| Format valid and invalid text | Only formatting invokes the formatter, errors leave the buffer unchanged |
| Missing executable | Local navigation and diagnostics still work, formatting fails gracefully |

Run with default options as well as legacy settings. The feature client normally
disables compiler checks, which can hide the current save-time build. Demonstrate
the failing default case before removal and land the passing test with the fix.

## Remove native dependencies in reviewable commits

1. Retire Checker, Toolchain#check, compiler output parsing, save scheduling and
   compiler diagnostic buckets. Preserve native cancellation, clearing, progress,
   ProjectDetect and the Job used by formatting. Convert compiler-specific
   Neovim and feature expectations to assert native behavior where applicable.
2. Remove Exporter, StdlibExport, Workspace::CompilerFacts, the Index hook,
   DefMapBuilder and types/engine consumers, and Origin::Compiler. Keep native
   compiler constants and declaration expansion. Compare types against the
   starting revision, including the five existing stdlib precision flags.
3. Remove cache/facts.cr and local/global facts persistence with its last caller.
   In cache/pack.cr move schema 9 to 10, reserve tag 3 and explicitly keep
   Expansions at 4. Test old-schema misses, rejection of retired tags and warm
   expansion reuse in spec/cache/pack_spec.cr. Ignore stale facts.pack files
   without deleting unrelated cache contents. Bump the patch and run
   `make version-sync` in the same commit as the schema change.
4. Remove compiler.enabled, compiler.facts and compiler.debounceMs from the
   settings schema and VS Code integration (#14). Preserve compiler.path and
   compiler.entries compatibility for discovery, formatting and native indexing.
   Replace per-file compiler warnings in lsp/server.cr. Rebuild and regenerate
   docs/settings.md with `bin/opal settings-doc`. Update architecture, cache
   documentation, CLI help and test tooling alongside the affected code.

Keep intermediate commits buildable by removing consumers before providers.
Run targeted specs and format checks per commit. Before closing #82 run the
full specs, version and boundary checks (native and without_mt), release build,
static linkage, both LSP suites, Neovim, runtime matrix, macro parity, book and
inference diffs, and Marten session, soak and sweep probes. Repeat the diagnostic
audit on Opal, Marten, nine Athena components and 17 compiling fixtures. The
starting result was zero findings over 972 files. Investigate any corpus change.

## Validate the browser toolchain · #90

The native host reports Crystal 1.22.3 and LLVM 23.1.8. emcc is absent from
the host PATH. The earlier #90 probe used Docker. Keep the cross-build isolated
and record compiler revision, LLVM version, SDK image digest and archive flags.
Start from sol-vin/crystal at 40e4003 and emsdk 6.0.12, rebuilding the fork
against LLVM 24. Repeat the earlier probes before committing to the bridge.

- Check TSNode struct returns, nested raise/rescue recovery and a subsequent
  successful query. Validate debug and release modules in Node and Binaryen,
  including the previous MacroTypeRef.resolve_constant_in failure.
- Exercise macro expansion, repeated open/edit/close, explicit tree disposal
  and GC under load. Capture compressed size, cold start and steady heap.
- Once these pass, build src/wasm.cr over src/opal/ide.cr with without_main,
  without_mt and crystal_tree_sitter_no_init. Use a single worker, MEMFS
  workspace and stdlib, and a versioned JSON bridge for init/open/change/close/query.
  Specify buffer ownership, error envelopes and document revisions. Compare
  native and WASM answers on the same fixture before adding editor bindings.

## Deliver the interactive showcase · #19

Run the module in a dedicated worker. Start with an editable multi-file example
that demonstrates hover, completion, diagnostics and cross-file definition.
Then add references, rename, hints, semantic tokens and macro preview. Test
UTF-16 positions, stale replies, worker restart and offline queries after asset
load. Verify exception recovery and memory use in Chromium, Firefox and Safari
before selecting the final stdlib packaging and publishing performance budgets.
