# Persistent index cache (Phase 11)

Design for the cache that lets opal skip parsing and lowering on
start. Measured before writing it (October 2026, release build, Crystal
1.22.0); the plan and its outcome are in the
[roadmap](../../archive/roadmap.md#phase-11--startup-and-warm-caches).

**As built** (differences from the design below):

- Local entries are validated by size + mtime (ns) only, so a hit
  doesn't read the file; global entries by size + content hash.
- Resolved requires are not stored: they are resolved on every load
  (~7 ms on Marten across workers), which keeps glob requires and new
  files correct without invalidating dependents.
- The build key is `VERSION` + `BUILD_ID` (`tools/build/build_id.sh`: digest of
  every file under `src/`, committed or not, and the grammar commit) +
  `SCHEMA` (`8`) in the header; the grammar ABI is implied by the grammar commit.
- Local packs are keyed by Crystal version, target and `CRYSTAL_PATH`.
- Commands: `opal cache info|clear [ROOT]`; no `--no-cache` for the
  other CLI commands (they don't use the cache).
- Packs aren't decoded lazily per file in practice: every indexed file is
  decoded at start (23–27 ms for Marten's 5.9 MB).
- `SCHEMA = 8` adds `PackKind::Expansions` sibling packs
  (`<pack>.expansions.pack`) in the global layer for eligible depth-0
  declaration macro expansions in stdlib and shard packs (below).

## Measurements

Marten (`tools/bench/external.sh`), 1955 indexed files; today `Index#load`
takes ~1.1 s on 8 workers.

| layer | files | source | encoded item trees | gzip | parse+lower (1 thread) | read+hash |
|---|---|---|---|---|---|---|
| stdlib (prelude closure) | 460 | 4.8 MB | 3.6 MB | 1.0 MB | 1.5 s | 6 ms |
| shards (`lib/`) | 149 | 0.8 MB | 0.85 MB | 0.19 MB | 0.24 s | 2 ms |
| project | 1346 | 4.8 MB | 1.5 MB | 0.3 MB | 1.4 s | 6–84 ms |

- Decoding all 1955 trees from one 6 MB binary file: 15–25 ms. Stat of
  every file: ~10 ms. `crystal env` + `crystal --version`: ~27 ms.
- Word sets: ~110k hashes for the Marten workspace (~0.9 MB as `u64`).
- This repo: 489 files, 3.6 MB encoded, load 0.73 s.

So a warm start fits well under the 300 ms target; the remaining cost
is DefMap building and require resolution, which step 1 measures.

## What a cached entry depends on

An `Items::ItemTree` depends only on the file's **text** and on the
opal build (grammar, lowering code):

- `{% if flag?(...) %}` is kept as `Cond`s and evaluated later (require
  resolution, DefMap), so target flags don't enter the tree.
- Ranges are byte offsets, so the file's path doesn't enter it either.
- Requires are stored as written (`Require#path`); resolving them depends
  on `CRYSTAL_PATH`, flags and the requiring file's location, so the
  resolved list (`Index::Entry#requires`) belongs to the project.

That is why trees of the stdlib and of shards can be shared between
projects, while resolved requires and word sets cannot.

## Two layers

| | global | project-local |
|---|---|---|
| where | `$XDG_CACHE_HOME/opal/` (else `~/.cache/opal/`); macOS `~/Library/Caches/opal/`; Windows `%LOCALAPPDATA%\opal\`; override `OPAL_CACHE_DIR` / `initializationOptions.cache.dir` | `<root>/.opal/cache/`, with `.opal/.gitignore` containing `*` |
| contents | item trees of the stdlib and of each shard version; `<pack>.expansions.pack` sibling packs for depth-0 macro expansions | item trees of project files, path dependencies and extra `CRYSTAL_PATH` entries; resolved requires; word sets; the list of global packs used |
| pack key | stdlib: `stdlib-<crystal version>-<hash of the stdlib's real path>`; shard: `shard-<name>-<version>` from `lib/.shards.info` | one manifest per project |

- **Entries are validated by content, not by key.** Every entry records
  size, mtime and a content hash. Shards are cloned per project (each
  `lib/` has its own mtimes) and people do patch files in `lib/`, so a
  global entry is used only if the size and content hash match. mtime is
  a shortcut: in the local layer same size and mtime → trust it without
  hashing; in the global layer an entry keeps the mtime of the checkout
  that wrote it, and that checkout's unchanged files are trusted
  without reading (Phase 15: ~600 reads per Marten warm start). Other
  checkouts and touched files are checked by content; entries aren't
  re-stamped (two checkouts would rewrite the pack on alternating
  starts).
- **Directory listings** (Phase 15): `<root>/.opal/cache/dirs.pack`
  keeps the names of each walked directory by its mtime (which changes
  on add, remove or rename), so an unchanged directory isn't opened.
  Children are still `stat`-ed (kinds, nested `shard.yml`).
- **Path dependencies** (`path:` in `shard.yml`; `lib/<name>` is a
  symlink) change like project code: they go into the local layer.
- **The stdlib pack grows.** Projects require different parts of the
  stdlib (json, http, ...). A pack is extended with new entries when a
  project needs files it lacks (merge → new pack → rename). Indexing the
  whole stdlib (1646 files) once in the background is a later option.
- **Eviction.** Packs record their last use; `opal/clearCache` and
  start-up housekeeping drop packs that weren't used for 30 days, and
  stdlib packs of Crystal installations that no longer exist.

## Invalidation key

Every pack header holds a build key; a mismatch means the pack is
ignored and rewritten, never an error.

- `Opal::VERSION`: bumped as part of the workflow
  ([development.md](../development.md#versions)).
- `Cache::SCHEMA`: an integer bumped when the file format changes.
- `Syntax::Grammar.abi_version` and the tree-sitter-crystal commit.
- `src/` content digest (`tools/build/build_id.sh`): hashes every file under
  `src/` (committed or not), so docs/spec/tools commits preserve packs while
  any analyzer change invalidates and rewrites them cleanly.

Crystal upgrades need no key: they change the stdlib path and version,
so the pack name changes. Specs use a temp cache directory.

## Hashes must be stable

Crystal's `String#hash` is seeded randomly per process (two runs of
`p "hello".hash` print different values). `ItemTree#fingerprint`
and word sets use the deterministic `StableHash` implementation instead.

## File format

Custom binary with `IO#write_bytes` (little-endian). JSON was rejected
because it is several times larger and slower to decode; MessagePack would
need a shard.

```text
header     magic "OPAL" | schema u32 (10) | build key str | kind u8
           (Stdlib / Shard / Local / reserved / Expansions) | pack key str
strings    string table: count, then length-prefixed UTF-8 (names, restrictions,
           docs and types repeat heavily; payloads refer to indices)
directory  per file: relative path, size u64, mtime i64, content hash u64,
           payload offset u32, length u32
payloads   per file: ItemTree — items (kind, visibility, origin, name, ranges,
           doc, detail, initializer flag, annotations, Cond tree, header, signature, includes,
           extends, children, MacroCall/InlineMacro, order), requires as written (+ conditions),
           mixins, recovered flag; local layer adds resolved requires and the word set
trailer    checksum u64 of everything above
```

- The directory allows decoding files lazily, one at a time.
- Packs are never modified in place. A writer writes `<name>.tmp.<pid>`
  and renames it over the pack, so readers (another editor, another
  opal) always see a whole file. A bad checksum or a short read
  means the pack is treated as missing.
- The codec is written by hand for every record. A round-trip spec
  (encode, then decode the stdlib and a fixture project, and compare
  fingerprints and `dump-items` output) catches a field added to `Item`
  but not to the codec.

## Persistent expansion packs (`PackKind::Expansions`, `SCHEMA = 8`)

`Workspace::Index#expansion_cache` (`Semantics::ExpansionCache`, LRU, 16,384
entries / 64 MiB) caches depth-0 declaration macro calls, inline macros, and
argument-free hooks in memory across `DefMap` rebuilds, validated by
`(macro_fingerprint, call_text_hash, HostRead log)`.

To share stdlib and shard expansion work across restarts and projects,
`Cache::Store` persists eligible entries in sibling packs
`<pack>.expansions.pack` (`PackKind::Expansions`, `SCHEMA = 8`) alongside
each stdlib or shard item pack in `packs/`.

- **Eligibility:** only depth-0 successful expansions whose `HostRead` log is
  empty or contains only `FlagRead` / `VersionRead` are persisted. Entries
  with `PathRead` or `TypeMetaRead`, generated macros, or any non-virtual
  path outside the pack root are excluded.
- **Process-independent keys and spans:** keys (`PersistedExpansionKey`) use
  pack-relative paths (`macro_path`, `macro_range`, `macro_fingerprint`,
  `call_path`, `call_range`, `call_text_hash`, `scope_full_name`,
  `owner_kind`) — never `FileId`s, `TypeId`s, or `ExpansionStore` IDs.
- **Payload:** each `PersistedExpansionEntry` stores `text`, a path-based
  `PersistedSpanMap` (where `nil` path represents `VIRTUAL_FILE_ID`),
  `raw_fingerprint`, `skipped_file`, `reads` (`Flag` / `Version` only), and
  `raw_tree` (`Items::ItemTree?`).
- **Bounds and lifecycle:** capped per pack at `MAX_EXPANSION_ENTRIES = 4096`,
  `MAX_EXPANSION_BYTES = 16 MiB`, and `MAX_EXPANSION_VARIANTS = 4` per key.
  Packs are loaded lazily on session cache miss, hydrated into the session
  LRU, written atomically on flush, touched for 30-day eviction, and
  reported in the `index ready` log line.

## Retired pack kinds

Schema 10 rejects earlier item layouts. Kind 3 is permanently reserved.
Expansion packs keep kind 4. Old project `facts.pack` and global
`stdlib-facts-*` files are never loaded. No manual migration is needed.

## Commands and options

- `opal lsp --no-cache` and `initializationOptions.cache.enabled =
  false`: neither read nor write.
- `opal/clearCache` (`workspace/executeCommand`): drops the project's
  local layer and the global packs it uses, then re-indexes.
- `opal cache info` / `cache clear` CLI for inspection.

## Open questions

- DefMap building and require resolution on a warm start are not
  measured yet. If they dominate, a later step can cache resolved
  views, but that needs invalidation over the whole require closure.
- Whether to index the full stdlib in the background so every project
  shares one complete stdlib pack.
