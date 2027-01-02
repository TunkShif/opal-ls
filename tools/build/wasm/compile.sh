#!/usr/bin/env bash
# Run from the repo root after make deps. Keep compiler and caches local.
set -euo pipefail
d=${1:?expected absolute scratch path}
mode=${2:-session}
source="tools/probes/wasm/$mode.cr"
case "$mode" in
  bridge) source=src/wasm.cr; flags=() ;;
  session) flags=() ;;
  closure) flags=(--release --emit llvm-ir) ;;
  *) exit 2 ;;
esac
export CRYSTAL_CACHE_DIR="$d/cache-$mode" PKG_CONFIG_PATH="$PWD/build/pkgconfig"
export CRYSTAL_PATH="$PWD/src:$PWD/lib:$d/src"
export LD_LIBRARY_PATH="$d/llvm/usr/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
compiler=${CROSS:-$d/crystal}
"$compiler" --version | tee "$d/compiler.txt"
grep -Fq 'LLVM: 24.' "$d/compiler.txt"
"$compiler" build "$source" "${flags[@]}" \
  --cross-compile --target=wasm32-unknown-emscripten --single-module --no-debug \
  --mattr=+mutable-globals,+bulk-memory,+sign-ext,+nontrapping-fptoint \
  -Dweb -Dwithout_mt -Dwithout_main -Dno_crash_handler -Dcrystal_tree_sitter_no_init \
  -o "$d/$mode"
