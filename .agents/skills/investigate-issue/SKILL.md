---
name: investigate-issue
description: >-
  Investigates reported bugs or plans new Crystal semantic conformance features
  in Opal. Use before writing code for any issue, bug fix, or language-feature
  task to verify Crystal compiler semantics, find the systematic root cause,
  and audit sibling constructs.
---

# Investigate Issue & Semantic Conformance

Use this workflow before coding on any bug fix or Crystal semantic feature so
changes address the systematic root cause rather than narrow point-patches.

## Steps

1. **Read local context for the affected subsystem.**
   Jump to the matching section of `docs/dev/gotchas.md` (e.g. `## Grammar`,
   `## Inference`, `## Compiler integration`, `## Editors and LSP tests`) and
   the relevant section of `docs/dev/architecture.md`.

2. **Verify ground-truth Crystal semantics against the installed compiler.**
   - Locate the compiler source shipped with `crystal`:
     ```sh
     STDLIB=$(crystal env CRYSTAL_PATH | tr ':' '\n' | grep -v '^lib$' | tail -1)
     ls "$STDLIB/compiler/crystal/semantic" "$STDLIB/compiler/crystal/macros"
     ```
   - Read how the compiler actually handles the construct (lookup, visibility,
     generics, call dispatch, macros, etc.).
   - Probe edge cases directly with `crystal run --no-codegen` or `crystal eval`
     (use temp files for multi-file rules such as `require` / file-private scope).

3. **Run the two-level zoom-out check.**
   - **Horizontal (intra-construct matrix):** enumerate every valid and invalid
     form of the construct itself—declaration kinds, receiver forms (`self.`,
     bare implicit self, explicit type/instance receivers), inheritance /
     `include` / `extend`, qualified (`Foo::X`, `::X`) vs unqualified lookups,
     and cross-file isolation.
   - **Vertical (sibling constructs):** step one level up to the parent Crystal
     language family and audit its siblings:
     - `private` visibility (#63/#71) → all visibility modifiers (`protected` #92, `public`)
     - `Hash#fetch` type-param capture (#50) → all `TypeParam`/`Subst` paths
       (class/module `T`, `forall`, ancestor `include`/`extend`, `T.new`, splat restrictions)
     - `class` quirk → all type/namespace kinds (`class`, `struct`, `module`,
       `enum`, `lib`, `alias`, `annotation`)
     - `def` lowering/dispatch → all callables (`def`, `abstract def`,
       `def self.x`, `def Foo.x`, `macro`, `fun`)

4. **Scope cleanly before coding.**
   - Fix siblings that share the same mechanism in the same change.
   - For distinct or larger sibling gaps (such as `protected` vs `private`),
     note or file a follow-up issue with exact `compiler/crystal/semantic/`
     references while context is fresh.
   - Check whether the change affects cached data (`Items::Item`, grammar pin,
     cache codec/schema, stable hash, compiler facts exporter) — if so, plan
     the patch version bump (`src/opal/version.cr` + `shard.yml`) and
     `spec/cache/pack_spec.cr` updates.

5. **Post or confirm the step-by-step plan**, then proceed to implementation
   and use the `add-tests` skill to cover the full semantic matrix.
