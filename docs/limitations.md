# Known limitations

- Diagnostics cover open buffers. Errors that depend on whole-program
  specialization may only appear when you build the project.
- References, rename and call/type hierarchy stay within the project that
  the request starts from.
- A macro call used as a value (`Slice[1, 2]`, `pp!`) and inline macro
  templates inside summarized `def` bodies (`{% begin %}`, `{{ @type }}`,
  `{% for %}`, `{% if %}` on `@type`/`@def`/generic params/`Tuple` &
  `NamedTuple` `T`) are evaluated lazily on demand during type inference
  (best-effort). Reflection sees the whole program rather than what was
  declared so far, with no "defined before" check. Macros needing
  `@type.instance_vars`, `@type.class_vars`, `run`/`env`/`system`/`read_file`,
  or unsupported evaluator methods stay untyped. Editing directly inside a
  `def` body that contains non-`flag?` inline macros still treats those
  blocks as opaque (`Missing`).
- Declaration macros, inline declaration macros (`{% for %}`, `{% begin %}`,
  `{% if %}`), and hooks (`inherited`, `included`, `extended`, `method_added`,
  `finished`) are expanded in program order by opal itself (plain no-block
  accessors and `forward_missing_to` use a fast path; `record`, bang
  accessors, and block-form accessors fall back to built-in rules if
  expansion fails). Expansions fail closed when they hit depth/step/output
  budgets, per-root fan-out or build-wide count/byte/time caps (configurable
  via `budgets.maxExpansions` and `budgets.macroExpansion`),
  `run`/`system`/`env`/`read_file`, `{% raise %}`, or unsupported macro
  methods.
- Editing inside a DSL macro block (`node X do ... end`) does not rebuild the
  declaration index when the edit keeps the generated declarations and the
  macro's reflection answers (`@type`, constants, paths, build flags, the
  Crystal version) the same; unchanged sibling nested macro subtrees (for
  example `ECR.def_to_s` or Lucky's `add_route`/`enforce_route_uniqueness`) are
  reused in place. The index is rebuilt when the edit makes the macro ask
  something new, when an answer depends on a declaration that comes later in
  the program, when a nested macro call's arguments change, when the macro runs
  `{% skip_file %}`, or when a changed expansion mutates a compile-time
  constant container.
- Unsupported macro inputs and unknown instance variable types can leave
  generated members or return types unresolved. Inference uses source and
  native expansions, including available return annotations.
- Inlay hints don't cover parameters.
- The server runs on one thread. Long requests yield to others, but requests
  run one at a time.
- Windows is untested: it may work, but nobody has tried it yet ([#16](https://github.com/TunkShif/opal-ls/issues/16)).

See [docs/dev/architecture.md](dev/architecture.md#known-limitations) for the
full list.

