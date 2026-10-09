# CONSTRAINTS: zigstorage

| Field     | Value         |
| --------- | ------------- |
| Module    | `zigstorage`  |
| Repo path | `zigstorage/` |

---

## 0. Rules of Engagement (Non-Editable)

This document is the **single source of truth** for scope, invariants, and architectural
boundaries. It outranks elegance, efficiency, convention, and the agent's own judgment.

1. **Authority.** Any proposed plan that conflicts with this document is automatically
   INVALID, regardless of code quality or performance benefit.
2. **Freedom axis.** The agent has full autonomy over algorithms, data structures, internal
   mechanics, naming, and file organization. The agent has **zero** autonomy over scope,
   invariants, and the limits in Section 4.
3. **Halt on conflict.** If a task cannot be completed without trading against an invariant or
   scope boundary, the agent MUST stop, report the conflict in the format given in Section 5,
   and wait for a human decision. Workarounds, silent scope expansion, and
   "temporary" exceptions are prohibited.
4. **No speculative construction.** During planning the agent MUST NOT introduce unrequested
   helper utilities, external libraries, abstraction layers, config surfaces, or extension
   points. Build what is asked; nothing anticipatory.
5. **Amendment.** Only a human may edit Sections 1–4. The agent may propose edits as a diff;
   it may not apply them.

---

## 1. Vision & Purpose

Owns byte storage over scheme-routed backends behind one address-shaped interface, with a
JSON format layer above it — delivered as three stacked layers (a Zig library, a C-FFI, and
a Swift wrapper) that reproduce the observable behaviour of the `../swiftstorage` SPM.

**Success condition:** one address names one asset on every backend and every layer — the
conformance suite passes against all five schemes, the Swift wrapper answers as the SPM
does, and `make validate` is clean on both toolchains with `make linux` and `make windows`
compiling.

---

## 2. Scope Boundaries

### IN-SCOPE

- `IN-1` — `Node` as the whole API: its operations, address canonicalisation, identity
  (`eql`/`hash`/`url`), and the closed-tagged-union dispatch onto a backend.
- `IN-2` — The five backends and their per-scheme semantics — `memory://`, `file://`,
  `container://`, `bundle://`, `http`/`https` — including root confinement, container
  resolution, and the HTTP status-to-error mapping. Adding a further scheme is ordinary
  work provided it lands as a union variant handled at every dispatch site.
- `IN-3` — Replacement sessions and durability: `open`/`write`/`append`/`save`/`close`,
  in-place mutation outside a session, and `moveTo`'s `mv` rule.
- `IN-4` — Streaming in both directions: `streamTo` off a backend, `streamFrom` composed
  from a session.
- `IN-5` — The JSON format layer: whole-file `load`/`save`, partial-key `getKey`/`setKey`,
  and their `*Data` variants.
- `IN-6` — The C boundary: `src/ffi.zig`, the runtime it installs, the hand-written
  `include/inferise_storage.h`, and the `src/header_test.zig` parity check.
- `IN-7` — The Swift wrapper as a passthrough over that boundary, restoring the SPM's
  `async` API.
- `IN-8` — The specification and its exercises: `src/conformance.zig`, the Zig and Swift
  test suites, the Python HTTP fixture, and the `cli/` and `web/` demos.
- `IN-9` — Two acknowledged gaps, closable on request: recursive directory removal (and
  the cross-device directory move that waits on it), and proxy support for the network
  backends.
- `IN-10` — Three local-filesystem operations beyond the SPM, requested by the harnesses
  (`zigclaude`, `zigcodex`, `zigacp`) so that no consumer needs `std.Io.Dir`:
  `createDirectory` (the directory and its parents, with an optional mode on the leaf),
  `setPermissions` (a POSIX mode on an asset or directory; no-op on Windows), and `list`
  (the immediate children of a directory, directories included, not recursive).
  `file://` and `container://` implement them; `memory://` models them; `bundle://` and
  `http(s)://` report `Unsupported`. Each crosses C and Swift per `INV-15`, and they are
  the one sanctioned divergence from `../swiftstorage`.

### OUT-OF-SCOPE

- `OUT-1` — Any change to `../swiftstorage`. It is the behavioural spec, read and never
  written.
- `OUT-2` — Any change to `styleguide/`. Separately cloned and gitignored; never edited,
  never committed.
- `OUT-3` — An S3 or other cloud-object backend, compare-and-swap, and every
  serialization format except JSON. Deferred in the Swift package and
  deferred here; closing one requires an amendment to `IN-n` first.
- `OUT-4` — Retry policy, backoff, connection pooling, response caching, and credential or
  authentication handling for the network backends. The backend classifies a status and
  reports; the caller decides what to do about it.
- `OUT-5` — Installation, packaging, and distribution. See `LIM-5`.
- `OUT-6` — Product surfaces on the demos. `cli/` and `web/` demonstrate the library; a
  route or command that is not one call into `Node` or `JsonFormat` is not ours.
- `OUT-7` — Re-deriving library behaviour above the C boundary. Address parsing, identity,
  and error mapping happen once, in Zig.

---

## 3. Invariants

The agent MUST ensure these are never broken during planning or execution. Each is stated as a
condition that holds **before and after** every operation.

### 3.1 Addressing and semantics

1. `INV-1` — An address is canonicalised at `init`, frozen for the node's life, and is the
   node's identity. There MUST be no setter, and `eql`/`hash` MUST agree with `node.url`.
2. `INV-2` — Every operation MUST dispatch through the closed `Scheme` union. Nothing above
   `Node` may branch on scheme, and a dispatch site MUST take a *pointer* to the backend —
   a copy loses session state silently.
3. `INV-3` — Every rooted backend MUST run `FileBackend.isConfined` before joining a path.
   An address that would escape its root is `InvalidUrl`. Normalising a path on the way in
   is not a substitute: `..` survives canonicalisation and `%2e%2e` decodes into one.
4. `INV-4` — `save` MUST commit by flushing and *then* renaming, in that order, with no
   opt-out.
5. `INV-5` — Results handed to a caller MUST be freed with the allocator the node was built
   with; state a store keeps MUST use that store's allocator. Crossing the two is a
   cross-allocator free.
6. `INV-6` — A scheme's assets MUST outlive any node addressing them. Two nodes at one
   address always see the same asset, including across the FFI.
7. `INV-7` — `streamTo` MUST hold one backend handle for the whole transfer, so a read can
   never straddle a commit. It MUST NOT be rebuilt from repeated ranged reads.
8. `INV-8` — `JsonFormat` MUST sit on top of the byte layer and MUST NEVER become a backend.
9. `INV-9` — The format layer is best-effort — missing, corrupt, or undecodable resolves to
   null — **except** that `setKey` MUST refuse to write a document it could not read.
   "No document yet" and "could not be read" MUST stay distinct.

### 3.2 Concurrency

10. `INV-10` — Locks MUST be `std.Io.RwLock`, never `std.Thread.RwLock`.
11. `INV-11` — A lock MUST NEVER be held across an `Io` operation — the clock counts — with
    the single exception of a session branch, where serialising is the semantics.

### 3.3 The C boundary

12. `INV-12` — A node handle and its callback context MUST stay valid until the callback
    runs. Byte buffers need only survive the submitting call; the library copies them.
13. `INV-13` — Releasing a handle MUST NEVER depend on the library being initialised, and
    neither the allocator nor the `Io` may be torn down while handles live. Every entry
    point MUST bracket with `acquireRuntime`/`releaseRuntime`.
14. `INV-14` — `include/inferise_storage.h` and `src/ffi.zig` MUST change together, and
    `src/header_test.zig` MUST pass.
15. `INV-15` — Every Zig capability MUST be exported across C and reach Swift. The wrapper
    is a passthrough or it is a second implementation; there is no third option.

### 3.4 Build integrity

16. `INV-16` — Two declarations exist solely for the build and MUST NOT be removed as dead
    code: the `comptime { _ = ffi; }` block in `src/module.zig`, without which the shipped
    library has no symbols, and `src/root.zig`, which is the only root `zig build docs` can
    take.
17. `INV-17` — `build.zig.zon`'s `.version` is the single source of truth for the version
    and MUST NOT be duplicated in source.
18. `INV-18` — A change is not done until `make validate` is clean. `make linux` and
    `make windows` MUST be run by hand at every milestone, and `cli/` or `web/` MUST be
    compiled by hand after either is touched — neither is in `validate`.

---

## 4. Operational & Architectural Limits

### 4.1 Allowed Dependencies

- Language / runtime baseline: `Zig 0.16.0, standard library only; std.Io preferred over
  std.posix. libc on every POSIX target — Runtime.processEnviron requires it. Swift 6.x
  (tools 6.2, macOS 26), Foundation only. Python 3 stdlib for scripts/http_fixture.py.`
- Permitted external Zig packages: `zigbuildx ONLY — pinned by .url and .hash in
  build.zig.zon, never by .path; imported from build.zig ONLY, never from src/, cli/ or web/;
  supplies the build system extensions build.zig uses — Archive (re-lays the static library
  so Apple's linker accepts it). The library itself takes no package dependency.`
- Permitted system frameworks: `CoreFoundation, on Darwin only, for bundle://.`
- Permitted Swift package dependencies: `swift-docc-plugin — dev-only command plugin for
  make docs-swift; no target links it.`
- Permitted internal modules: `src/ (imported through module.zig), cli/, web/, include/,
  Sources/, Tests/, scripts/.`
- Permitted tooling: `zlint and the Swift tools, invoked by absolute path under
  /usr/local/inferise/.`
- **Everything not listed above is FORBIDDEN.** Adding a dependency requires a Section 5 halt.

### 4.2 Forbidden Patterns

- `LIM-1` — No deprecated Zig APIs and no deprecation warning left behind. Read
  `styleguide/ZIGMIGRATE.md` before using any `std` API not verified against 0.16.0.
- `LIM-2` — No direct sibling-file imports. Types come through the directory's `module.zig`
  barrel.
- `LIM-3` — No second primary public struct in a file, and no supporting type nested inside
  the primary one.
- `LIM-4` — No disabled SwiftLint rule and no suppression comment. It runs `--strict` with
  zero violations; fix the code.
- `LIM-5` — No installed or distributed artifact: no committed `.a`, no `.binaryTarget`, no
  install step, nothing outside the build tree.
- `LIM-6` — No build driven outside the Makefile, and never install the static library with
  a bare `b.installArtifact`. Zig 0.16 can emit a misaligned archive member Apple's linker
  skips; `zigbuildx.Archive.install` is what re-lays it.
- `LIM-7` — No "cleaning up" a required no-op: `_ = self;` on a backend operation is what
  lets `inline else` dispatch every variant through one shape.
- `LIM-8` — No vtable or hand-written scheme dispatch beside the union, and no scheme
  spelled into an address that does not have one (`container://`, `bundle://`).
- `LIM-9` — No decoding of a query component, no userinfo or fragment accepted, and no port
  or query on a local scheme.
- `LIM-10` — No `Request.head` slice held across reading the body in `web/`. Copy the key
  and content type first; the buffer is reused.
- `LIM-11` — No hand-declared CoreFoundation or libc binding beyond the minimum needed, and
  every `Create`/`Copy` result is released exactly once. Nothing checks these at compile time.
- `LIM-12` — No `MemoryBackend.reset` outside a test. It destroys live nodes.
- `LIM-13` — No commits, pushes, or tags without an explicit human instruction to make one.

---

## 5. Validation Criteria

Before presenting a plan, the agent MUST run this checklist and report the result.

A plan is **VALID** if and only if:

- It breaks no invariant in Section 3.
- Every deliverable maps to a listed `IN-n` responsibility.
- It touches nothing in the `OUT-n` list.
- It introduces no dependency outside 4.1.
- It uses no pattern listed in 4.2.
- It adds no unrequested utility, abstraction, or extension point (Rule 0.4).

If any item fails, the plan is **INVALID**. The agent does not repair the plan by
relaxing a constraint; it halts per Rule 0.3 and escalates:

```text
CONFLICT: [task]
  Violates: [INV-n | OUT-n | LIM-n]
  Reason:   [why the task cannot be done within the constraint]
  Options:  1. [compliant alternative, with its cost]
            2. [amendment required, and what it would loosen]
  Awaiting human decision.
```
