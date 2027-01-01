# Incremental analysis correctness and performance

Rechecked the post-CPA audit and the shared declaration environment proposal on
`dev/next` at `bec9715`. This plan complements #100. The first change should
protect rename after dependency edits. A wrong edit can change a user's code.

## Reproduction baseline

Local macOS ARM64, Crystal 1.22.3, release build, `OPAL_ARGS=--no-cache`,
real stdlib. Stdio clients used unsaved overlays and disabled warm-up unless
stated. Timings describe this machine and workload. No rename edits were applied.

| Finding | Current result | Decision |
| --- | --- | --- |
| Cross-file consistency (F1) | Definition moved to B. References and rename still selected A until the caller changed. Caller diagnostics stayed stale in both directions at 0 and 150 ms debounce. | Fix first |
| Repeated free variables (F2) | Two valid programs produced false `type.return_mismatch` errors. | Fix overload matching |
| Publication progress (F3) | Small missing require published in 246 ms after two additional build attempts. Both large-file trials failed to publish the new first document version. | Fix scheduling and observable exhaustion |
| Saved compiler diagnostics (F4) | Compiler-backed publication and exported facts were retired in #82. The runtime check passed cold, warm, legacy and missing-toolchain modes. | Keep the runtime check |
| Diagnostic evidence (F5) | Top-level assignment, return, missing named argument and uncovered union examples now report. Implicit yield and called untyped parameter cases still miss errors. | Extend coverage beyond #120 |

## Correctness work to schedule

### P0 — Keep references, rename and published diagnostics consistent

In `tools/fixtures/workspace`, open `src/shapes.cr` with classes A and B,
each defining `identify`, and `Maker#make` returning `A.new`. Open `src/app.cr`
requiring shapes and calling `Maker.new.make.identify`. Prime both owners'
references and rename. Change only the factory to `B.new`. The caller must
disappear from A's edits and appear exactly once in B's. Repeat in reverse.
For diagnostics use `Circle.new.area.upcase` and change the return of
`Circle#area` between `123` and `"a"`. Wait for the untouched caller to clear
and re-report its error without another caller edit.

1. In `Types::Engine#invalidate_summaries`, evict dependent call facts and
   file completeness markers alongside inference results. Today changed
   names drive call-fact eviction independently. Clear the affected view if
   reads are unavailable. Guard rename against an intervening program change.
2. Track summary reads in `body_call_facts` even on its uncached inference
   path. Keep partial navigation evidence separate from complete negative
   results. Propagate incompleteness to warm-up and the reference fast path.
3. Return affected reader identities through `IDE::Session#apply_index_update`.
   Reschedule open readers on open, change, close/revert, deletion and watched
   disk changes. A caller version alone cannot distinguish two dependency
   revisions. Check view generation and source revision before publication.
4. Compare incremental results against a fresh session at **every** edit.
   Assert exact locations, rename edits, hover, definition and diagnostics.
   Include cached and uncached calls, budget cuts, same-name overload additions,
   a corrected dependency opened over disk, and unrelated views. #13 covers
   a different problem involving dependency folders.

### P0 — Enforce repeated restrictions before ranking overloads

Use `def decide(x : T, y : T) forall T; 1; end` and unrestricted
`def decide(x, y); "fallback"; end` in the same class. In a method returning
String call `decide(1, "s")`. Repeat with `x : Array(T)` and `[1]`.
Crystal returned the fallback for both and 1 for both matching controls
with second argument 2. Opal inferred Int32 for both conflicting calls.

Model the binding and subsequent restriction in Crystal 1.22.3
`compiler/crystal/semantic/restrictions.cr:891–921`. Give each candidate
its own match context in `Types::CallResolver#compat`. Isolate union
alternatives, retain uncertainty, and keep inference unification separate.
Compare selected definitions, inferred types, coverage and diagnostics for
positional, reordered named, nested, receiver, splat, block and union cases
with and without a fallback. Preserve the unrestricted, restricted and mixed
union controls in the CPA suite. Run inference and book diffs.

### P0 — Publish current cheap diagnostics under load

Open `app.cr` with `1.previous_wrong` and wait for its error. Replace it with
a missing relative require plus a class of N trivial methods. Immediately
change `shapes.cr` to a different missing require. With 100 methods both
published and the second took 273 ms. With 4,000 the second took 2.224 and
2.217 seconds. The first had no current publication even after another second.

`IDE::Session#diagnostics` acquires typing before cheap rules when all rules
are enabled. The LSP retries the whole pass up to 40 times at 50 ms and
silently returns on exhaustion. Instrument where progress stops before
attributing large-file cost to map building. Publish syntax and require
results independently, merge only current groups, and rotate pending files
between bounded work units. Keep completed work outside transient inference.
Unwind on cooperative abort before yielding. Record exhaustion separately
from a completed clean pass.

Test exact document versions and program generations with a deterministic
abort budget, cold views, two queued files, cancellation, rapid edits and
close/reopen. Require current cheap errors on both files without another
request. Never revive an obsolete semantic error or erase a current cheap one.

### P1 — Measure diagnostic misses and decide error policy

Extend #93 with paired valid and invalid programs and per-site expected
outcomes. The valid-corpus zero-finding gate cannot detect missed errors.
Record detected, missed, incomplete with reason, and skipped sites by rule.

- Crystal rejects `class V; def f; yield; end; end; V.new.f`. Opal only
  reported the explicit `&` form. Share yield evidence between overload
  resolution and structural diagnostics. Include forwarding and macro cases.
- Crystal rejects `def g(x); x.no_such_method; end; g(1)`. Opal cleared the
  prior error and reported nothing. Pilot bounded checks of observed matched
  specializations alongside #91. Preserve unknown and unreachable cases.
- Crystal accepts an uncalled `def f : Int32; "oops"; end` inside a class.
  Opal flags the contradiction. Decide whether to keep this editor policy
  or distinguish it from an instantiated error before changing severity.

Keep the 28-project precision gate at both audit levels. Retest unsaved
overlays with real and synthetic preludes. Keep #105 grammar work separate.

## Performance work and decision points

These are local observations with diagnostics off. Repeat on identical
hardware and source before claiming a change across releases.

### P1 — Bound residency independently of open documents

Opened all 20 `tools/probes/*.cr` files except `diag_audit.cr` in the Opal
workspace. Requested selection on each, then one semantic token range
from 1:0 to 5:0 per file. Sampled `opal/memoryStats` with GC and trim.

| Point | Built maps | GC live MiB |
| --- | ---: | ---: |
| Initial | 1 | 60.4 |
| Selections | 1 | 56.0 |
| Semantic ranges | 21 | 270.1 |
| All closed | 13 | 199.5 |

`Workspace::Index#evict_idle_views` skips every view containing an open
file. First instrument private bytes, map lifetime, active readers, retained
typing and rebuild time. Compare today's policy against a switchable cap
on inactive semantic maps, then a byte budget. Protect active readers and
builds. Keep overlay text, syntax and revision available. Prune displaced
typing and caches. Revisit tabs with unsaved edits and compare answers with
a fresh session. Repeat the Marten sweep and measure peak memory, post-GC
memory, rebuilds and revisit p95. Keep view eviction independent of F1 until
retaining search records across eviction is demonstrably safe.

**Decision on the companion sharing proposal.** Stop if bounded residency
meets memory and revisit goals. Otherwise measure common ordered declaration
prefixes, outstanding hooks and macro state, and simulate which owners a
child must copy. Pilot one sealed prelude per compatible workspace only if
the trace shows meaningful savings. Fork before finished hooks, finalize
each program independently, isolate mutable lookup caches and verify that
siblings cannot mutate the base. Fall back to a full build on unsupported
inputs. Compare against independent builds across project, spec and loose
views, including macro source locations and negative lookups. Defer
cross-revision identity, persistent snapshots and concurrent readers until
the pilot demonstrates a net benefit and native lifetimes are verified.

### P1 — Reduce repeated edit and workspace symbol work

Six alternating trials on `src/opal/workspace/index.cr`, zero-based line
160, measured median time through a selection request. Ten separate space
insertions took 22.01 ms, a batch 2.80 ms and one equivalent insertion
2.52 ms. Selection took 0.05 ms idle and 26.94 ms behind five symbol
queries for successive prefixes of `index`.

Coordinate with #94. Preserve every ordered edit and coalesce only derived
work between observers. Flush before reads, saves and relevant workspace
events. Test cancellation of superseded symbol requests separately. Compare
incremental and fresh results after interleaved edits and queries.

### Measure references and warm-up before changing budgets

Marten `9c29576b`, target open plus 100 sorted Marten specs with a hover
per spec, declarations included. One cold and one repeat search for
`Request#method` took 515 and 67 ms with 15 locations each. The type
search returned 522 locations in 36 and 35 ms. Within each pair the
locations agreed. The old 521 versus 522 discrepancy needs a location diff.

In a separate session with the target unopened, warm-up finished by the
10-second sample. After 40 seconds both method searches returned 15
locations in 10 and 5 ms. Opal self-warm-up also completed by 10 seconds.
Marten and Opal recorded four and one aborted slices respectively, both
with zero incomplete bodies. The historical five-second timeouts and
long single-file warm-up remain stress cases.

Extend #95 instrumentation with time spent filtering candidates, acquiring
maps, scanning, inferring and assembling results. Compare exact sets after
F1, elapsed time to complete results, cancellation and interactive latency.
Run repeated cold, idle, post-edit and eviction trials. Track distinct
affected bodies and call sites separately from retry counts before tuning
specialization limits. Keep range-token pruning and the existing solver
controls intact.

## Delivery and tracking

Start with a failing fresh-versus-incremental regression for F1, then land
the conservative correctness fix before narrower invalidation. F2 can be
developed independently. Reuse F1 generation checks for F3. Keep each
correctness change independently reviewable under #100. Treat #93, #94
and #91 as related work with separate acceptance criteria. Run native
and virtual session fixtures for shared IDE changes so #90 inherits the
same semantics. The browser bridge can continue independently of the
optional sharing experiment.
