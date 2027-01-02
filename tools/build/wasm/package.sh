#!/usr/bin/env bash
# Publish the archive only after testing a fresh extraction.
set -euo pipefail
d=$PWD/build/wasm
stage=$(mktemp -d "$d/package.XXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/licenses" "$stage/check"
cp LICENSE "$stage/licenses/opal"
cp vendor/tree-sitter/LICENSE "$stage/licenses/tree-sitter"
cp vendor/tree-sitter-crystal/LICENSE "$stage/licenses/tree-sitter-crystal"
cp lib/tree_sitter/LICENSE "$stage/licenses/crystal-tree-sitter"
cp "$d/yaml-0.2.5/License" "$stage/licenses/libyaml"
stdlib=$("$CRYSTAL" env CRYSTAL_PATH | tr ':' '\n' | tail -n 1)
for root in "$stdlib/.." "$stdlib/../../.."; do
  if [[ -f "$root/LICENSE" ]]; then
    cp "$root/LICENSE" "$stage/licenses/crystal"
    if [[ -f "$root/NOTICE.md" ]]; then cp "$root/NOTICE.md" "$stage/licenses/crystal-notice.md"; fi
    break
  fi
done
node tools/build/wasm/stdlib.cjs "$d/stdlib" "$stage/stdlib.json.gz"
cp wasm/README.md wasm/{opal,worker}.{cjs,d.cts} \
  wasm/{runtime,client,browser,thread}.mjs wasm/browser.d.mts \
  docs/dev/design/wasm-bridge.md "$stage/"
COPYFILE_DISABLE=1 tar --no-xattrs -czf "$stage/opal-wasm.tar.gz" \
  -C "$stage" licenses README.md opal.cjs opal.d.cts worker.cjs worker.d.cts wasm-bridge.md \
  runtime.mjs client.mjs browser.mjs browser.d.mts thread.mjs stdlib.json.gz \
  -C "$d" bridge.mjs bridge.wasm compiler.txt native-version.txt
tar -xzf "$stage/opal-wasm.tar.gz" -C "$stage/check"
node tools/probes/wasm/package.cjs "$stage/check"
mv "$stage/opal-wasm.tar.gz" "$d/opal-wasm.tar.gz"
echo "Verified $d/opal-wasm.tar.gz"
