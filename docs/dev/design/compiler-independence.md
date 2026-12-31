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

Keep stock Crystal 1.22.3 and LLVM 23.1.8 for native development. The
[isolated session probe](../../../tools/probes/wasm/README.md) records the
LLVM 24 compiler, SDK checksums, Apple Silicon options and test commands.
Use its native output as the reference for the same fixture in Node.

1. Validate both Crystal optimization modes with Binaryen and Node, including
   the previous MacroTypeRef.resolve_constant_in failure. Keep the linker
   settings fixed. Require nested exception recovery and a successful query
   after collection. Trap unexpected fiber switches.
2. Before designing the bridge, repeat open/edit/close across multiple files
   with a mounted stdlib. Compare diagnostic creation and clearing, completion,
   references, definition locations and UTF-16 conversion against native.
   Exercise parser disposal and measure cold start, compressed assets and
   retained heap across batches. Separate compiler optimization from link
   optimization. Compare source-only startup with cached declarations only
   after establishing this baseline.
3. Once these checks pass, build src/wasm.cr over src/opal/ide.cr with
   without_main, without_mt and crystal_tree_sitter_no_init. Keep one worker
   and use MEMFS for workspace and stdlib. Follow the experimental
   [worker contract](wasm-bridge.md)
   for init/open/change/close/query with explicit buffer ownership, structured
   errors and document revisions. Run the same tests through the bridge.

## Deliver the interactive showcase · #19

Run the module in a dedicated worker. Start with an editable multi-file example
that demonstrates hover, completion, diagnostics and cross-file definition.
Then add references, rename, hints, semantic tokens and macro preview. Test
UTF-16 positions, stale replies, worker restart and offline queries after asset
load. Verify exception recovery and memory use in Chromium, Firefox and Safari
before selecting the final stdlib packaging and publishing performance budgets.
