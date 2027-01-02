# WASM session probe

Run the probe in a fresh module with a private MEMFS. The first run
uses two files and no stdlib. The second mounts the native compiler’s
Crystal sources and relative symlinks under /stdlib. Both use the same
Linux analysis triple and compare answers to a native reference.

The mounted run checks project and stdlib definitions, completion, references
and 50 open/edit/fix/close cycles. Each edit replaces a numeric argument
after an emoji using UTF-16 positions. The class method call must produce
`call.no_overload` and clear on correction. The bridge replay separately checks a receiverless call, a typed
assignment, an instantiated untyped method and an implicit block requirement.

The runner reports module load, source mounting, index construction and
ten-cycle batch times separately. After each batch it collects garbage and
reports Boehm heap capacity, heap minus free bytes and WASM linear memory.
Timings and memory are measurements excluded from answer comparisons.
MEMFS buffers, JS and engine overhead are outside the Boehm heap. Browser
latency and total resident memory require separate measurements.

## Local build

Run `make wasm` from the repository root. It produces the
`build/wasm/opal-wasm.tar.gz` after the native and WASM bridge replies match.
Use `make wasm-check` for the same build plus both session tests.
`make wasm-closure` runs the separate optimized compiler regression.

Install the usual native Opal dependencies, Node 24 or newer and Docker.
On Apple Silicon the first build prepares a Linux x86_64 sysroot and QEMU
in build/wasm. It needs network access to fetch toolchain inputs and
container images. Subsequent builds reuse them. No host LLVM installation
is required. For Ubuntu 24.04 x86_64, install libz3-4, libedit2, libxml2,
libpcre2-8-0 and zstd. The workflow uses this path.

To try a native LLVM 24 build of the pinned Crystal fork, pass
`make wasm CROSS=/absolute/path/to/crystal`. This overrides the compiler
executable. The build still stages the matching fork sources and runtime
archives and links with the pinned Emscripten image.

## GitHub Actions

[Opal WASM distribution](../../../.github/workflows/wasm.yml) runs manually or via
`workflow_call` on Ubuntu 24.04 x86_64. It calls `make wasm-check` and `make wasm-browser-check` and uploads
the verified archive as `opal-wasm` separately from the test evidence. The workflow has read-only repository
access and publishes no releases.

The native reference uses the repository's Crystal setup action. The cross
compiler, SDK, libLLVM and libyaml downloads are checksum verified. The
snapshot libLLVM package can disappear from the LLVM apt mirror. If it
does, verify a replacement with the compiler and both probes before updating
its URL and digest in `tools/build/wasm/setup.sh`.

The default job uses the fork's default optimization and em++ -O2. Download
`wasm-session-probe` and run the following from its extracted root with Node 24.

```sh
node tools/probes/wasm/verify.cjs build/wasm/session build/wasm/native.txt
# Use the same Crystal source tree as the native baseline for the mounted run.
node tools/probes/wasm/verify.cjs build/wasm/session build/wasm/native-full.txt "$STDLIB"
```

Enable `check_release` to additionally test the optimized closure reproducer.
The step is expected to fail on 40e4003. Its failure propagates to the job,
and `wasm-closure-evidence` preserves the LLVM IR and module for diagnosis.
This test alone cannot establish full session release compatibility.

## Worker boundary replay

The [v1 contract](../../../docs/dev/design/wasm-bridge.md) is exercised by
the distribution entrypoint in `src/wasm.cr`. From the repository root, after building the session
probe, use the same scratch directory and compiler environment. The native
runner expects the staged stdlib at `$D/stdlib`.

```sh
crystal build -Dwithout_mt -Dcrystal_tree_sitter_no_init tools/probes/wasm/bridge.cr -o "$D/native-bridge"
node tools/probes/wasm/bridge.cjs native "$D"
bash tools/build/wasm/compile.sh "$D" bridge
# Inside the pinned SDK image with the repo as working directory
bash tools/build/wasm/link.sh "$D" bridge
```

The native run saves expected JSON responses. The link step compiles the C objects, validates the WASM module and runs the Node
replay. To repeat from the workflow artifact, place the matching stdlib
sources in `build/wasm/stdlib` and run
`node tools/probes/wasm/bridge.cjs wasm "$PWD/build/wasm"`.

## Inputs

- Local reference compiler Crystal 1.22.3. Use the repo's vendored C libraries.
- Cross-compiler [sol-vin/crystal](https://github.com/sol-vin/crystal/tree/40e4003db3d4938905545bd2e48ce7328d02c65c)
  at 40e4003db3d4938905545bd2e48ce7328d02c65c built against LLVM 24.0.0.
  Verify with `"$CROSS" --version`. The fork's `src/raise.cr` traps on LLVM 23.
- [Wavellite toolchain-sdk](https://github.com/sol-vin/wavellite/releases/tag/toolchain-sdk)
  Linux x86_64 compiler archive SHA-256
  `de2a31c15ca3489b26ec87666092c66a814862dbb6e7b96240183ec08c298b61`.
  SDK `llvm-24-emscripten-sdk-emsdk-6.0.12.tar.zst` SHA-256
  `3e208f6ecc220675f037cfcdce04c04e48ab0a9b8d81107f3dbeefcd52473410`.
  Only the non-threaded runtime archives are needed from the second download.
- Emscripten 6.0.12. The local probe image included LLVM 24 host libraries
  on top of `emscripten/emsdk@sha256:77638e6c215a65f25a704c0c831d5c2463a8c0468a58c6cb82489dbe621dfa05`.
  Check the compiler's dynamic dependencies separately.
- [libyaml 0.2.5](https://pyyaml.org/download/libyaml/yaml-0.2.5.tar.gz)
  source SHA-256 `c642ae9b75fee120b2d96c712538bd2cf283228d2337df2cf2988e3c02678ef4`.

## Apple Silicon

The Linux binary needs x86-64-v3. Rosetta rejected it on the test machine.
The working fallback used Ubuntu 26.04 arm64 QEMU user mode with
`qemu-x86_64 -cpu max -L /path/to/amd64-sysroot` and the Linux compiler.
The sysroot needs the ELF loader, libLLVM.so.24.0 and all dependencies from
`ldd`. QEMU from Ubuntu 24.04 crashed reading /proc/self/maps.

For a native compiler, test a private arm64 build of LLVM 24 with
`-DLLVM_TARGETS_TO_BUILD="AArch64;WebAssembly"` and point the fork's
`LLVM_CONFIG` at its llvm-config when building the compiler with host
Crystal. Candidate LLVM revision `46a4d89434f409f4f9e0912592ea1d1556ab1304`
reports 24.0.0git. This route is unverified. Check the version gate,
both backends and the tests below before adopting it. Keep the native Opal
toolchain unchanged.

## Run from the repository root

Use absolute paths for the scratch directory `D`, extracted compiler
directory `FORK`, cross-compiler executable or wrapper `CROSS`, extracted
SDK `SDK` and libyaml source `YAML_SRC`. Keep generated files outside the
source tree. Preserve paths across containers or copy the intermediates.

```sh
set -eu
export CRYSTAL_CACHE_DIR=$PWD/.crystal-cache PKG_CONFIG_PATH=$PWD/build/pkgconfig
P=$PWD/tools/probes/wasm
mkdir -p "$D"
crystal run -Dwithout_mt -Dcrystal_tree_sitter_no_init "$P/session.cr" > "$D/native.txt"

ts=$PWD/vendor/tree-sitter/lib
g=$PWD/vendor/tree-sitter-crystal/src
emcc -O2 -fPIC -fwasm-exceptions -I"$ts/include" -I"$ts/src" -c "$ts/src/lib.c" -o "$D/ts.o"
for f in parser scanner; do
  emcc -O2 -fPIC -fwasm-exceptions -I"$g" -c "$g/$f.c" -o "$D/$f.o"
done
(
  mkdir -p "$D/yaml"
  cd "$D/yaml"
  emcc -O2 -fwasm-exceptions -I"$YAML_SRC/include" -DYAML_VERSION_MAJOR=0 \
    -DYAML_VERSION_MINOR=2 -DYAML_VERSION_PATCH=5 '-DYAML_VERSION_STRING="0.2.5"' \
    -c "$YAML_SRC"/src/*.c
  emar rcs "$D/libyaml.a" ./*.o
)

export CRYSTAL_PATH="$PWD/src:$PWD/lib:$FORK/src"
for mode in debug release; do
  opt=
  if [ "$mode" = release ]; then opt=--release; fi
  CRYSTAL_CACHE_DIR="$D/cache-$mode" "$CROSS" build "$P/session.cr" $opt \
    --cross-compile --target=wasm32-unknown-emscripten --single-module --no-debug \
    --mattr=+mutable-globals,+bulk-memory,+sign-ext,+nontrapping-fptoint \
    -Dweb -Dwithout_mt -Dwithout_main -Dno_crash_handler -Dcrystal_tree_sitter_no_init \
    -o "$D/$mode"
  em++ --js-library "$PWD/tools/build/wasm/traps.js" -O0 -sASSERTIONS=0 --profiling-funcs \
    -fwasm-exceptions -sWASM_LEGACY_EXCEPTIONS=1 -sMODULARIZE=1 -sINVOKE_RUN=0 \
    -sNO_EXIT_RUNTIME=1 -sALLOW_MEMORY_GROWTH=1 -sINITIAL_MEMORY=134217728 \
    -sSTACK_SIZE=16777216 -Wl,--gc-sections -sFILESYSTEM=1 -sEXPORTED_RUNTIME_METHODS=FS \
    -sEXPORTED_FUNCTIONS=_opal_probe_run --no-entry "$D/$mode.o" "$D/ts.o" \
    "$D/parser.o" "$D/scanner.o" "$D/libyaml.a" "$SDK"/wasm-deps/nothreads/*.a \
    -o "$D/$mode.js"
  wasm-opt --all-features --metrics "$D/$mode.wasm" -o /dev/null
  node "$P/verify.cjs" "$D/$mode" "$D/native.txt"
done
```

Use the SDK's upstream/bin directory for wasm-opt. Keep the linker at -O0
in both runs to isolate Crystal optimization. The script checks the Node
engine's module validation, nested exception recovery, hover before and
after 100 edits and collection, definition count, token count, hint count
and clean diagnostics. Fiber switches throw immediately. A successful run
prints `WASM session matches native output`.

## LLVM 24 validation results

The single-worker session matched native output on Node 24.19.0 and 26.15.1
with default Crystal optimization. Relinking the same object at -O2 passed
both engines and reduced the gzipped module from 8,252,479 to 5,161,287
bytes. These figures exclude the JS loader and stdlib.

Crystal `--release` with the linker at -O0 produced invalid WebAssembly.
The initial session fixture failed in `DefMapBuilder#non_empty_macro_body_in?`.
Two calls to the same loader supplied three and four arguments respectively.
Node required four. Binaryen rejected the first call with an empty stack.
Keep this gate open even when the link-only optimization passes.

### Standalone regression check

Use the same cross-compile command with `closure.cr` in place of `session.cr`.
At link time keep the Crystal object and libgc.a as the only object and
archive inputs. Run Binaryen and check the module directly without the
session comparison script.

```sh
node -e 'new WebAssembly.Module(require("node:fs").readFileSync(process.argv[1]))' "$D/$mode.wasm"
```

On fork 40e4003 the captured proc validates without optimization and
prints `captured` when invoked. With `--release`, Node rejects the call in
`lookup` with the same three-versus-four argument error. As a control,
replace the last argument of `Node.new` with `s.name` to remove the capture.
That variant validates under `--release` and prints `abc`.

With `--emit llvm-ir`, the unoptimized lookup calls through a function
pointer with either Site alone or context plus Site. The optimized IR
inlines the non-null context branch. The null branch directly calls the
capturing function with Site alone even though its definition requires
context plus Site. This mismatch is present before linking and accounts for
the missing WebAssembly argument. Verify any compiler fix against both variants,
then repeat the full session matrix before accepting release builds.
