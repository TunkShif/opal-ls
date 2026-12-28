#!/usr/bin/env bash
# Keeps Opal version numbers in sync across:
#   - src/opal/version.cr (source of truth)
#   - shard.yml
#   - editors/vscode/package.json
#   - editors/vscode/package-lock.json
#
# Usage:
#   tools/build/version.sh --check          # fail if any file differs from src/opal/version.cr
#   tools/build/version.sh --sync           # update other files from src/opal/version.cr
#   tools/build/version.sh <X.Y.Z>          # set all files to <X.Y.Z>

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
VERSION_CR="$ROOT/src/opal/version.cr"
SHARD_YML="$ROOT/shard.yml"
PKG_JSON="$ROOT/editors/vscode/package.json"
LOCK_JSON="$ROOT/editors/vscode/package-lock.json"

read_version_cr() {
  sed -n 's/.*VERSION = "\([^"]*\)".*/\1/p' "$VERSION_CR" | head -1
}

read_shard_yml() {
  sed -n 's/^version: *\([^ ]*\)$/\1/p' "$SHARD_YML" | head -1
}

read_json_version() {
  node -e '
    const fs = require("fs");
    const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
    console.log(data.version || "");
  ' "$1"
}

read_lock_root_version() {
  node -e '
    const fs = require("fs");
    const data = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
    console.log((data.packages && data.packages[""] && data.packages[""].version) || "");
  ' "$1"
}

check_all() {
  local want="${1:-$(read_version_cr)}"
  local status=0
  local v_cr v_shard v_pkg v_lock v_lock_root

  v_cr="$(read_version_cr)"
  v_shard="$(read_shard_yml)"
  v_pkg="$(read_json_version "$PKG_JSON")"
  v_lock="$(read_json_version "$LOCK_JSON")"
  v_lock_root="$(read_lock_root_version "$LOCK_JSON")"

  for pair in \
    "src/opal/version.cr:$v_cr" \
    "shard.yml:$v_shard" \
    "editors/vscode/package.json:$v_pkg" \
    "editors/vscode/package-lock.json:$v_lock" \
    "editors/vscode/package-lock.json(packages['']):$v_lock_root"
  do
    local file="${pair%%:*}"
    local got="${pair#*:}"
    if [ "$got" != "$want" ]; then
      echo "ERROR: $file has version '$got', expected '$want'" >&2
      status=1
    fi
  done

  if [ "$status" -eq 0 ]; then
    echo "OK: all version files match $want"
  fi
  return "$status"
}

write_all() {
  local target="$1"
  if [[ ! "$target" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.+][0-9A-Za-z.-]+)?$ ]]; then
    echo "ERROR: '$target' is not a valid semantic version" >&2
    exit 2
  fi

  node -e '
    const fs = require("fs");
    const [versionCr, shardYml, pkgJson, lockJson, target] = process.argv.slice(1);

    // src/opal/version.cr
    const cr = fs.readFileSync(versionCr, "utf8");
    const nextCr = cr.replace(/VERSION = "[^"]*"/, `VERSION = "${target}"`);
    if (nextCr === cr && !cr.includes(`VERSION = "${target}"`)) {
      throw new Error(`Could not locate VERSION in ${versionCr}`);
    }
    fs.writeFileSync(versionCr, nextCr);

    // shard.yml
    const shard = fs.readFileSync(shardYml, "utf8");
    const nextShard = shard.replace(/^version: .*$/m, `version: ${target}`);
    if (nextShard === shard && !/^version: /m.test(shard)) {
      throw new Error(`Could not locate version in ${shardYml}`);
    }
    fs.writeFileSync(shardYml, nextShard);

    // editors/vscode/package.json
    const pkg = JSON.parse(fs.readFileSync(pkgJson, "utf8"));
    pkg.version = target;
    fs.writeFileSync(pkgJson, JSON.stringify(pkg, null, 2) + "\n");

    // editors/vscode/package-lock.json
    const lock = JSON.parse(fs.readFileSync(lockJson, "utf8"));
    lock.version = target;
    if (lock.packages && lock.packages[""]) {
      lock.packages[""].version = target;
    }
    fs.writeFileSync(lockJson, JSON.stringify(lock, null, 2) + "\n");
  ' "$VERSION_CR" "$SHARD_YML" "$PKG_JSON" "$LOCK_JSON" "$target"

  echo "Synced all version files to $target"
}

case "${1:-}" in
  --check)
    check_all "${2:-}"
    ;;
  --sync)
    write_all "$(read_version_cr)"
    ;;
  ""|-h|--help)
    sed -n '2,10p' "$0"
    exit 0
    ;;
  *)
    write_all "$1"
    ;;
esac
