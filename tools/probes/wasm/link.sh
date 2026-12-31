#!/usr/bin/env bash
# Run inside the Emscripten image with the repo read-only and scratch writable.
set -euo pipefail
d=${1:?expected absolute scratch path}
mode=${2:-session}
p=$PWD/tools/probes/wasm
ts=$PWD/vendor/tree-sitter/lib
g=$PWD/vendor/tree-sitter-crystal/src
cd "$d"
exports=_opal_probe_run
case "$mode" in
  session)
    emcc -O2 -fPIC -fwasm-exceptions -I"$ts/include" -I"$ts/src" -c "$ts/src/lib.c" -o ts.o
    for f in parser scanner; do
      emcc -O2 -fPIC -fwasm-exceptions -I"$g" -c "$g/$f.c" -o "$f.o"
    done
    (
      mkdir -p yaml
      cd yaml
      emcc -O2 -fwasm-exceptions -I../yaml-0.2.5/include -DYAML_VERSION_MAJOR=0 \
        -DYAML_VERSION_MINOR=2 -DYAML_VERSION_PATCH=5 '-DYAML_VERSION_STRING="0.2.5"' \
        -c ../yaml-0.2.5/src/*.c
      emar rcs ../libyaml.a ./*.o
    )
    args=(-O2 ts.o parser.o scanner.o libyaml.a wasm-deps/nothreads/*.a)
    ;;
  bridge)
    # Reuse the C objects built by the session probe in this scratch directory.
    args=(-O2 ts.o parser.o scanner.o libyaml.a wasm-deps/nothreads/*.a)
    exports=_opal_boot,_opal_request,_opal_response_size,_malloc,_free
    ;;
  closure) args=(-O0 wasm-deps/nothreads/libgc.a) ;;
  *) exit 2 ;;
esac
em++ --js-library "$p/traps.js" -sASSERTIONS=0 --profiling-funcs \
  -fwasm-exceptions -sWASM_LEGACY_EXCEPTIONS=1 -sMODULARIZE=1 -sINVOKE_RUN=0 \
  -sNO_EXIT_RUNTIME=1 -sALLOW_MEMORY_GROWTH=1 -sINITIAL_MEMORY=134217728 \
  -sSTACK_SIZE=16777216 -Wl,--gc-sections -sFILESYSTEM=1 -sEXPORTED_RUNTIME_METHODS=FS \
  -sEXPORTED_FUNCTIONS="$exports" --no-entry "$mode.o" "${args[@]}" -o "$mode.js"
/emsdk/upstream/bin/wasm-opt --all-features --metrics "$mode.wasm" -o /dev/null
if [[ $mode == session ]]; then
  node "$p/verify.cjs" "$mode" native.txt
  node "$p/verify.cjs" "$mode" native-full.txt "$d/stdlib" | tee lifecycle.txt
  gzip -nkf session.wasm
  wc -c session.wasm session.wasm.gz
elif [[ $mode == bridge ]]; then
  node "$p/bridge.cjs" wasm "$d"
else
  node -e 'new WebAssembly.Module(require("node:fs").readFileSync("closure.wasm"))'
fi
