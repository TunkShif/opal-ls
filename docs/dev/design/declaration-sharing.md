# Declaration sharing measurements

**Decision for #129 — retain the 12-view limit and defer a prelude checkpoint.**
The 50 measured views all reached the same five failed expansions before
returning from the prelude. None qualifies under a policy requiring fully
understood effects. Making an independent copy of each changed owner looks
cheap, but validating the input files and require results already takes most
of the time spent walking the prelude with a warm expansion cache.

## Baseline and method

Measured on Apple silicon, macOS, Crystal 1.22.3, Opal 0.29.17, probe
`08f0119` and runtime `4862d23`. Marten was at `9c29576b`. The release server
used the native worker defaults. The replay disabled disk caches, diagnostics
and warm-up. Each run completed 20 selection and semantic range requests
apiece, then three cycles over the eight most recent tabs. Revisited token
results matched. Both policies completed 21 builds through the last cycle.

| All tabs open, after GC and trim | 12 additional views | Unlimited |
| --- | ---: | ---: |
| Resident programs including the project | 13 | 21 |
| Live GC heap | 201.1 MiB | 280.1 MiB |
| macOS physical footprint | 335.0 MiB | 375.0 MiB |
| First visit back to the oldest tab after closing all | 30.3 ms | 0.23 ms |
| Builds after revisiting | 22 | 21 |

These are individual runs. The oldest tab incurred one real rebuild with
the cap. The separate probe runs below measure declaration work only.

## Observed prelude

The probe observes the first root after recursive requires return and before
the remaining roots and the FIFO `finished` queue. Each view still builds,
finalizes and owns its own map and query caches. The probe records the DFS
visit order and every actual resolver invocation, including repeated and
empty results. It excludes library views with additional inputs. Root lists
that select the same program are counted once.

Opal's project, spec and 20 scripts, both Marten views, nine Athena projects
and 17 compiling fixtures all visited 298 prelude files in 339 require
lookups. The prefix contained 584 owners, 206 installed expansions, 230
recorded expansion reads, no pending finished hooks, no committed constant
values and no pinned constant trees. There were 11 builder scratch trees
and two cached expansion trees. They stay private. The Marten project and
spec programs ended with 7 and 304 committed values respectively.

| First failure in each source region | Files visited by then | Observed reason |
| --- | ---: | --- |
| `gc/boehm.cr:52` | 213 | External command |
| `intrinsics.cr:19,166` | 217 | Unresolved `Crystal::LLVM_VERSION` |
| `math/libm.cr:92` | 221 | Unresolved `Crystal::LLVM_VERSION` |
| `time/location.cr:176` | 289 | Invalid generated syntax for `record` |

The first failure is inside a recursive require walk. The preceding 212
file visits do not establish a resumable root boundary. Even a smaller
prefix would need evidence that all enclosing scopes and transactions are
closed.

## Copy and validation estimates

For each owner, the probe records the initial lengths of the site's arrays,
nested type directory and each member family. During a normal full build
these structures grow by appending. Comparing them with their final lengths
charges for a changed record and each affected container once, including the
member directory when an existing overload list grows. Newly declared
suffix objects are required in both designs. The model additionally charges
every child for a private type slot array.

| Prefix payload | Logical bytes per independent program |
| --- | ---: |
| Owner records, directories and lists | 1,054,344 |
| Installed expansion records and placement arrays | 53,776 |
| 3,790 distinct installed expansion items and private arrays | 1,664,416 |
| Total | 2,772,536 |

Source items already belong to the workspace. The model excludes them,
cacheable text, signatures, read and span data, native allocations, hash
bucket overhead, spare capacity, derived lookup caches and secondary indexes.
It counts installed items once by identity. It assumes a stationary checkout
and no edits to prefix placements.

| Completed view | Copied owners | Existing families | Detached bytes before 4,696 bytes of slots |
| --- | ---: | ---: | ---: |
| Opal project or script | 42 | 31 | 49,676 |
| Opal spec | 42 | 31 | 49,700 |
| Marten project | 52 | 64 | 69,544 |
| Marten spec | 54 | 67 | 70,144 |
| Nested macro DSL fixture | 1 | 0 | 2,716 |

For N retained programs and B bytes of shareable payload, the estimate is
`(N - 1) × B - sum(detached_bytes + slot_bytes)`. At N = 13 the model
projects **11.4 MiB** with owners alone or **31.1 MiB** including installed
expansions. At N = 21 those projections are 19.0 and 51.8 MiB. These are
hypothetical logical savings before continuation metadata, validation
manifests, leases or retained generations. No sharing was enabled.

Across the project and 20 Opal scripts the median warm prefix walk took
**13.2 ms**, the complete declaration build 29.0 ms, and validation
**9.3 ms**. Validation rereads and hashes current text, then repeats require
resolution outside the index cache. It omits host-read replay and proof of
external effects. The difference between the two prefix medians leaves
about 3.8 ms before copying and those extra checks. A generation-based
validator would need a separate measurement.

## Verification and next decision

`--verify` compared all 50 ordinary final maps with traced builds and
independent builds bypassing the expansion cache. Within each index the
prefix manifests, declaration digests and blockers agreed. The final digest
covers ordered declarations and locations, private ownership, mixins,
generated text and mappings, constants, diagnostics, uncertainty and build
statistics. Multi-view runs kept the previous ordinary map through a sibling
build and GC and checked its digest again. File IDs are index-local.

A separate prelude with a pending `finished` hook produced different
bodies when only one child added a method. Both orders and repeated builds
agreed with Crystal's `true` and `false` results. Another synthetic prelude
exposed a negative require, nested containers, a host-bound type and two
pinned trees. These checks exercise independent builds. Before enabling
sharing, repeat them against actual forks, including a reader held across
a source edit, cancellation, eviction, changed negative lookups and
per-program hook registration. Require a cheaper validator and reproducible
handling of the five failed expansions before starting that work.

## Reproduction

Run from the repository root on a stationary checkout.

```sh
make release verify-static bin/probes/declaration_prefix
OPAL_ARGS=--no-cache python3 tools/bench/view_residency.py --limit 0 --cycle 8
OPAL_ARGS=--no-cache python3 tools/bench/view_residency.py --cycle 8
bin/probes/declaration_prefix . --verify \
  $(grep -l '^require "../../src/opal"' tools/probes/*.cr | head -20) \
  spec/ide/diagnostics_spec.cr
bin/probes/declaration_prefix . --verify --trace tools/probes/startup.cr
bin/probes/declaration_prefix tools/external/marten --verify spec/marten_spec.cr
for component in clock contracts dotenv image_size mime negotiation password_hasher routing spec
do
  bin/probes/declaration_prefix "tools/external/athena/src/components/$component" --verify
done
for root in tools/fixtures/conformance_semantics/*
do
  test -d "$root" || continue
  test "$(basename "$root")" = uncompilable_project && continue
  bin/probes/declaration_prefix "$root" --verify
done
```
