# WASM worker contract v1

This is a proposed interface for #90. The executable contract lives in
[the bridge probe](../../../tools/probes/wasm/bridge.cr) and its
[Node replay](../../../tools/probes/wasm/bridge.cjs). It is experimental.
Keep it separate from native Opal and the browser distribution.

## Lifetime and ownership

One dedicated worker owns one Emscripten module and one synchronous
`Opal::IDE::Session`. The host mounts trusted files in private MEMFS under
`/workspace` and `/stdlib` before boot. The workspace has no symlinks.
The worker alone can call the exports. Never accept raw pointers from
editor messages or allow concurrent calls.

1. Call `void opal_boot(void)` exactly once per module. It initializes GC
   and the Crystal runtime. Send the JSON init request before opening files.
2. Encode each request as UTF-8 without a terminator. Allocate its byte length
   with the module's malloc, check for allocation failure and copy the bytes
   into a fresh view of linear memory.
3. Call `const uint8_t *opal_request(const uint8_t *ptr, int32_t len)` with
   a valid allocation and nonnegative byte length. The host owns this buffer
   and frees it in a finally block. Crystal copies the input.
4. Read `int32_t opal_response_size(void)` and copy or decode exactly that
   many UTF-8 bytes at the returned address before the next request. Crystal
   retains the response string. The caller must never free its pointer.
   Recreate memory views after calls because memory growth detaches old views.
5. On a trap, allocation failure or `restart_required`, discard the module.
   Recreate it from the mounted snapshot and reopen current editor buffers.
   Worker termination is the cancellation mechanism for a blocked request.

## Messages and revisions

One request maps to one response. Use nonnegative signed 32-bit integers for
request IDs, revisions and position components. A client tracks outstanding
IDs per worker instance. Discard responses from earlier worker instances.
Every mutation is serialized. Only publish a query result when its revision
still matches the latest acknowledged workspace revision and there are no
pending edits.

```json
{"v":1,"id":1,"op":"init"}
{"v":1,"id":1,"revision":0,"result":true}
{"v":1,"id":2,"op":"open","revision":0,"path":"demo.cr","text":"value = 42"}
{"v":1,"id":2,"revision":1,"result":true}
{"v":1,"id":3,"op":"query","revision":0,"path":"demo.cr","kind":"diagnostics"}
{"v":1,"id":3,"revision":1,"error":"stale_revision"}
```

The revision covers the whole workspace because editing a dependency can
invalidate answers in other files. Start at zero after init. Require the
current revision on every subsequent operation. Successful open, change
and close increment it once. Queries and rejected requests leave it unchanged.
Restart before exhausting the revision counter. A stale request must be
reconciled with the current editor state before retrying.

| Operation | Inputs beyond the envelope | Successful result |
|---|---|---|
| init | none | true |
| open | path, text | true |
| change | path, full replacement text | true |
| close | path | true, disk snapshot visible again |
| query | path, kind, position except for diagnostics | query-specific data |

Paths are workspace-relative slash-separated .cr names. Reject absolute
paths, empty segments, dot segments, backslashes and NUL. Only open
documents can be changed, closed or queried. Opening an existing overlay
fails. Source locations can also refer to read-only /stdlib/ paths.

Positions are zero-based line and column fields on the request. Columns
count UTF-16 code units. Reject out-of-bounds and split-surrogate positions
by round-tripping the byte offset. Ranges contain start and end positions
with an exclusive end.

| Query kind | Result |
|---|---|
| hover | markdown and range, or null for no hover |
| completion | sorted array of labels |
| definition, references | array of path and range objects |
| diagnostics | array of code, message and range objects |

Replies include v, id, revision and exactly one of result or error. Invalid
JSON or a missing valid ID returns a null ID. Recoverable errors include
invalid_json, invalid_request, unsupported_version, not_initialized,
already_initialized, stale_revision, invalid_path, already_open, not_open,
invalid_position, unsupported_operation and unsupported_query. A failure
inside the session can leave state uncertain and requires a fresh worker.

## Acceptance and remaining work

The GitHub Actions probe runs the same messages natively and through the
WASM exports. It checks errors, subsequent queries, edits across two files,
a stale close after reopening, diagnostics and Unicode positions. The
native executable reads one JSON message per line solely for this test.

The Node worker adapter in the extracted archive exercises queued edits,
stale query rejection and replay of unsaved buffers after termination.
Repeat those checks in browser workers before publishing a browser target.
Verify the compiler release regression, bound request sizes and decide which
completion details and diagnostic metadata the editor needs. The current
probe uses full-text changes. The separate lifecycle probe exercises
incremental UTF-16 edits directly against the session.
