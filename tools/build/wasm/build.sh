#!/usr/bin/env bash
set -euo pipefail
d="$PWD/build/wasm"
scripts="$PWD/tools/build/wasm"
sdk=emscripten/emsdk@sha256:77638e6c215a65f25a704c0c831d5c2463a8c0468a58c6cb82489dbe621dfa05
mkdir -p "$d"
arch=$(uname -m)
platform=$(uname -s)
emulate=false
if [[ $arch == arm64 || $arch == aarch64 ]]; then
  emulate=true
fi
# A change in any pinned toolchain input invalidates the prepared directory.
stamp=$(cksum "$scripts/setup.sh" "$scripts/prepare.sh")
if [[ $(cat "$d/setup.stamp" 2>/dev/null || true) != "$stamp" || ! -x "$d/crystal" ]]; then
  if [[ $platform == Linux && $arch == x86_64 ]]; then
    bash "$scripts/setup.sh" "$d"
  else
    docker run --rm --platform linux/amd64 -v "$scripts:/scripts:ro" -v "$d:/work" \
      ubuntu:24.04 bash /scripts/prepare.sh
    if [[ $emulate == true && ! -f "$d/qemu-x86_64" ]]; then
      docker run --rm --platform linux/arm64 -v "$d:/work" ubuntu:26.04 bash -ec \
        'apt-get update -qq && apt-get install -y -qq --no-install-recommends qemu-user >/dev/null && cp /usr/bin/qemu-x86_64 /work/'
    fi
  fi
  echo "$stamp" > "$d/setup.stamp"
fi
mounts=(-v "$PWD:/repo:ro" -v "$d:/work" -w /repo)
compile() {
  if [[ -n ${CROSS:-} || ( $platform == Linux && $arch == x86_64 ) ]]; then
    bash "$scripts/compile.sh" "$d" "$1"
  elif [[ $emulate == true ]]; then
    docker run --rm --network none --platform linux/arm64 "${mounts[@]}" \
      -e CROSS=/repo/tools/build/wasm/qemu.sh -e CRYSTAL_WORKERS=1 ubuntu:26.04 \
      bash tools/build/wasm/compile.sh /work "$1"
  else
    docker run --rm --network none --platform linux/amd64 "${mounts[@]}" \
      -e LD_LIBRARY_PATH=/work/root/lib/x86_64-linux-gnu ubuntu:24.04 \
      bash tools/build/wasm/compile.sh /work "$1"
  fi
}
link() {
  docker run --rm --network none --platform linux/amd64 "${mounts[@]}" "$sdk" \
    bash tools/build/wasm/link.sh /work "$1"
}
if [[ ${1:-} == wasm-closure ]]; then
  compile closure
  link closure
  exit
fi
stdlib=$("$CRYSTAL" env CRYSTAL_PATH | tr ':' '\n' | tail -n 1)
test -f "$stdlib/prelude.cr"
"$CRYSTAL" --version > "$d/native-version.txt"
# Stage only the selected compiler's sources, with their relative symlinks intact.
sources=$(mktemp -d "$d/stdlib.XXXXXX")
cp -R "$stdlib/." "$sources/"
if [[ -d "$d/stdlib" ]]; then mv "$d/stdlib" "$d/old-stdlib-$$"; fi
mv "$sources" "$d/stdlib"
if [[ -d "$d/old-stdlib-$$" ]]; then rm -rf "$d/old-stdlib-$$"; fi
native_flags=(-Dwithout_mt -Dcrystal_tree_sitter_no_init)
if [[ ${1:-} == wasm-check ]]; then
  "$CRYSTAL" build "${native_flags[@]}" tools/probes/wasm/session.cr -o "$d/reference"
  "$d/reference" > "$d/native.txt"
  "$d/reference" "$d/stdlib" | tee "$d/native-full.txt"
  compile session
  link session
fi
"$CRYSTAL" build "${native_flags[@]}" tools/probes/wasm/bridge.cr -o "$d/native-bridge"
node tools/probes/wasm/bridge.cjs native "$d"
compile bridge
link bridge
bash "$scripts/package.sh"
