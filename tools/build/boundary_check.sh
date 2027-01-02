#!/bin/sh
# Verifies Opal's multi-entrypoint layer boundaries at compile time:
#   1. `src/opal/core.cr` compiles with zero `Opal::IDE`, `Opal::LSP`,
#      `Opal::Compiler`, `Opal::Cache`, `Opal::Workspace::CompilerFacts`,
#      `Workspace::Project.detect`, `Workspace::Index#facts`, or `#store`.
#   2. `src/opal/ide.cr` compiles with zero `Opal::LSP`, `Opal::Compiler`,
#      `Opal::Cache`, `Opal::Workspace::CompilerFacts`, `Project.detect`,
#      `Index#facts`, or `Index#store`.
#   3. `src/opal/ide.cr` also compiles cleanly under `-Dwithout_mt`
#      (single-threaded / WASM target contract).
#   4. `src/opal/wasm/bridge.cr` compiles cleanly (native + `-Dwithout_mt`)
#      with zero `Opal::LSP`, `Opal::Compiler`, or `Opal::Cache`.
#   5. `src/opal/lsp.cr` compiles with zero `Opal::Wasm`.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
CRYSTAL=${CRYSTAL:-crystal}
CRYSTAL_FLAGS=${CRYSTAL_FLAGS:--Dcrystal_tree_sitter_no_init}

mkdir -p "$ROOT/build"
TMPDIR_BC=$(mktemp -d "$ROOT/build/.boundary.XXXXXX")
trap 'rm -rf "$TMPDIR_BC"' EXIT

cat > "$TMPDIR_BC/check_core.cr" << 'EOF'
require "../../src/opal/core"

{% if Opal.has_constant?("IDE") %}
  {% raise "BOUNDARY VIOLATION: src/opal/core.cr transitively defined Opal::IDE" %}
{% end %}
{% if Opal.has_constant?("LSP") %}
  {% raise "BOUNDARY VIOLATION: src/opal/core.cr transitively defined Opal::LSP" %}
{% end %}
{% if Opal.has_constant?("Compiler") %}
  {% raise "BOUNDARY VIOLATION: src/opal/core.cr transitively defined Opal::Compiler" %}
{% end %}
{% if Opal.has_constant?("Cache") %}
  {% raise "BOUNDARY VIOLATION: src/opal/core.cr transitively defined Opal::Cache" %}
{% end %}
{% if Opal::Workspace.has_constant?("CompilerFacts") %}
  {% raise "BOUNDARY VIOLATION: src/opal/core.cr transitively defined Opal::Workspace::CompilerFacts" %}
{% end %}
{% if Opal::Workspace::Project.class.has_method?("detect") %}
  {% raise "BOUNDARY VIOLATION: src/opal/core.cr defined Opal::Workspace::Project.detect" %}
{% end %}
{% if Opal::Workspace::Index.has_method?("facts") || Opal::Workspace::Index.has_method?("stdlib_facts") %}
  {% raise "BOUNDARY VIOLATION: src/opal/core.cr defined CompilerFacts accessors on Workspace::Index" %}
{% end %}
{% if Opal::Workspace::Index.has_method?("store") || Opal::Workspace::Index.has_method?("local") %}
  {% raise "BOUNDARY VIOLATION: src/opal/core.cr defined disk-cache accessors on Workspace::Index" %}
{% end %}

# Exercise key core types so semantic analysis type-checks them.
vfs = Opal::VFS.new
proj = Opal::Workspace::Project.new("/tmp", [] of String, nil, nil, Opal::Platform.default_triple)
idx = Opal::Workspace::Index.new(proj, vfs)
engine = Opal::Types::Engine.new(Opal::Semantics::DefMap.new, vfs)
_ = {idx, engine}
EOF

cat > "$TMPDIR_BC/check_ide.cr" << 'EOF'
require "../../src/opal/ide"

{% if Opal.has_constant?("LSP") %}
  {% raise "BOUNDARY VIOLATION: src/opal/ide.cr transitively defined Opal::LSP" %}
{% end %}
{% if Opal.has_constant?("Compiler") %}
  {% raise "BOUNDARY VIOLATION: src/opal/ide.cr transitively defined Opal::Compiler" %}
{% end %}
{% if Opal.has_constant?("Cache") %}
  {% raise "BOUNDARY VIOLATION: src/opal/ide.cr transitively defined Opal::Cache" %}
{% end %}
{% if Opal::Workspace.has_constant?("CompilerFacts") %}
  {% raise "BOUNDARY VIOLATION: src/opal/ide.cr transitively defined Opal::Workspace::CompilerFacts" %}
{% end %}
{% if Opal::Workspace::Project.class.has_method?("detect") %}
  {% raise "BOUNDARY VIOLATION: src/opal/ide.cr defined Opal::Workspace::Project.detect" %}
{% end %}
{% if Opal::Workspace::Index.has_method?("facts") || Opal::Workspace::Index.has_method?("stdlib_facts") %}
  {% raise "BOUNDARY VIOLATION: src/opal/ide.cr defined CompilerFacts accessors on Workspace::Index" %}
{% end %}
{% if Opal::Workspace::Index.has_method?("store") || Opal::Workspace::Index.has_method?("local") %}
  {% raise "BOUNDARY VIOLATION: src/opal/ide.cr defined disk-cache accessors on Workspace::Index" %}
{% end %}

vfs = Opal::VFS.new
proj = Opal::Workspace::Project.new("/tmp", [] of String, nil, nil, Opal::Platform.default_triple)
idx = Opal::Workspace::Index.new(proj, vfs)
state = vfs.open("file:///tmp/demo.cr", "class Demo; def hi; 1; end; end\n", 1_i64)
idx.update(state)
typing = Opal::IDE::Typing.new(idx.def_map, vfs)
analysis = Opal::IDE::Analysis.new(state, idx)
tokens = Opal::IDE::SemanticTokens.new(state, Opal::IDE::Bodies.new(state), idx.def_map)
diags = Opal::IDE::Diagnostics.new(state, idx).run
_ = {typing, analysis, tokens, diags}
EOF

cat > "$TMPDIR_BC/check_wasm.cr" << 'EOF'
require "../../src/opal/wasm/bridge"

{% if Opal.has_constant?("LSP") %}
  {% raise "BOUNDARY VIOLATION: src/opal/wasm/bridge.cr transitively defined Opal::LSP" %}
{% end %}
{% if Opal.has_constant?("Compiler") %}
  {% raise "BOUNDARY VIOLATION: src/opal/wasm/bridge.cr transitively defined Opal::Compiler" %}
{% end %}
{% if Opal.has_constant?("Cache") %}
  {% raise "BOUNDARY VIOLATION: src/opal/wasm/bridge.cr transitively defined Opal::Cache" %}
{% end %}
{% if Opal::Workspace.has_constant?("CompilerFacts") %}
  {% raise "BOUNDARY VIOLATION: src/opal/wasm/bridge.cr transitively defined Opal::Workspace::CompilerFacts" %}
{% end %}
{% if Opal::Workspace::Project.class.has_method?("detect") %}
  {% raise "BOUNDARY VIOLATION: src/opal/wasm/bridge.cr defined Opal::Workspace::Project.detect" %}
{% end %}

bridge = Opal::Wasm::Bridge.new("/tmp", "/tmp")
_ = bridge
EOF

cat > "$TMPDIR_BC/check_lsp.cr" << 'EOF'
require "../../src/opal/lsp"

{% if Opal.has_constant?("Wasm") %}
  {% raise "BOUNDARY VIOLATION: src/opal/lsp.cr transitively defined Opal::Wasm" %}
{% end %}
EOF

echo "checking src/opal/core.cr..."
# shellcheck disable=SC2086
"$CRYSTAL" build --no-codegen $CRYSTAL_FLAGS "$TMPDIR_BC/check_core.cr"

echo "checking src/opal/ide.cr..."
# shellcheck disable=SC2086
"$CRYSTAL" build --no-codegen $CRYSTAL_FLAGS "$TMPDIR_BC/check_ide.cr"

echo "checking src/opal/ide.cr (-Dwithout_mt)..."
# shellcheck disable=SC2086
"$CRYSTAL" build --no-codegen -Dwithout_mt $CRYSTAL_FLAGS "$TMPDIR_BC/check_ide.cr"

echo "checking src/opal/wasm/bridge.cr..."
# shellcheck disable=SC2086
"$CRYSTAL" build --no-codegen $CRYSTAL_FLAGS "$TMPDIR_BC/check_wasm.cr"

echo "checking src/opal/wasm/bridge.cr (-Dwithout_mt)..."
# shellcheck disable=SC2086
"$CRYSTAL" build --no-codegen -Dwithout_mt $CRYSTAL_FLAGS "$TMPDIR_BC/check_wasm.cr"

echo "checking src/opal/lsp.cr..."
# shellcheck disable=SC2086
"$CRYSTAL" build --no-codegen $CRYSTAL_FLAGS "$TMPDIR_BC/check_lsp.cr"

echo "OK: core.cr, ide.cr, wasm/bridge.cr, and lsp.cr boundaries verified (native + without_mt)"
