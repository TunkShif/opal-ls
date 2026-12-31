#!/usr/bin/env bash
# Extract the pinned Linux x86_64 cross-toolchain into an isolated scratch directory.
set -euo pipefail
cd "${1:?expected scratch directory}"

fetch() {
  local url=$1 digest=$2 file=${1##*/}
  if [[ -f $file ]] && printf '%s  %s\n' "$digest" "$file" | sha256sum -c --status; then
    return
  fi
  curl --fail --location --silent --show-error --retry 3 "$url" -o "$file"
  printf '%s  %s\n' "$digest" "$file" | sha256sum -c -
}

base=https://github.com/sol-vin/wavellite/releases/download/toolchain-sdk
compiler=crystal-wasm-linux-x86_64-40e4003db3d4938905545bd2e48ce7328d02c65c.tar.zst
sdk=llvm-24-emscripten-sdk-emsdk-6.0.12.tar.zst
llvm=libllvm24_24~++20261219082410+f11cb31a3155-1~exp1~20261219202423.2003_amd64.deb
fetch "$base/$compiler" de2a31c15ca3489b26ec87666092c66a814862dbb6e7b96240183ec08c298b61
fetch "$base/$sdk" 3e208f6ecc220675f037cfcdce04c04e48ab0a9b8d81107f3dbeefcd52473410
fetch "https://apt.llvm.org/noble/pool/main/l/llvm-toolchain-snapshot/$llvm" a4f2fdc8a1036ec7a4c7973ca78650b6989c4546a5b88d2cf191f29161415f80
fetch https://pyyaml.org/download/libyaml/yaml-0.2.5.tar.gz c642ae9b75fee120b2d96c712538bd2cf283228d2337df2cf2988e3c02678ef4
tar --zstd -xf "$compiler"
tar --zstd -xf "$sdk" --wildcards '*wasm-deps/nothreads/*.a'
tar -xzf yaml-0.2.5.tar.gz
dpkg-deb -x "$llvm" llvm
