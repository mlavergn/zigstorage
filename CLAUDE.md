# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project

Zig Storage is a Zig 0.16.0 port of the Swift `InferiseStorage` SPM at `../swiftstorage`: byte storage over scheme-routed backends (memory, file, container, bundle) behind one interface, with a JSON format layer on top. It ships three stacked layers — the Zig library (`src/`), a C-FFI and header (`include/`), and a Swift wrapper (`Sources/InferiseStorage/`) that restores the SPM's `async` API.

**`../swiftstorage` is the behavioural spec.** Read `../swiftstorage/CLAUDE.md` and the relevant `Sources/InferiseStorage/*.swift` before changing semantics — error mapping and edge cases come from there. It is **left untouched** by this work.

**The Swift wrapper, not the Zig API, restores the Swift-facing shape.** Never contort the Zig layer to suit the boundary.

## Build / Test

Always drive builds through the Makefile — never raw `zig build` or `swift build`.

- `make validate` — the gate: clean → format → lint → build → test, across **both** toolchains. Run before considering a change done.
- `make linux` / `make windows` — cross-compile checks. **Not in `validate`**, so run them by hand at every milestone; they are the only Linux/Windows coverage this repo has.
- `swift build` alone does not work by design. The Swift package finds the static library through a pkg-config file that `zig build` generates into `zig-out/lib/pkgconfig`; the Makefile sets `PKG_CONFIG_PATH`. Nothing is installed outside the build directory.
- `zlint` and the Swift tools are invoked by absolute path under `/usr/local/inferise/`, not from PATH.

## Architecture

- **`Storage` is the root.** It owns the four backends and routes by scheme through `backendFor`. The operations live on `Node` and take a `*Storage`: the address reads as the subject (`node.read(&storage, .all)`), while `Node` stays a pure address with no back-pointer and no lifetime tie. The FFI holds one process-global `Storage`.
- **Dispatch is a closed tagged union**, not a vtable — adding a scheme cannot compile until every dispatch site handles it.
- **`src/conformance.zig` is the executable specification.** Generic over the backend, instantiated once per backend. Behavioural changes belong there and must hold for all four. Swift tests cover the FFI boundary only and must not duplicate it.
- **`AsyncStorage` is an adapter, not a second implementation.** Every operation forwards to the identical `Node` method.
- **The format layer sits on top of the byte layer** and must never become a backend.

## Concurrency

The Zig core is **async and thread-safe**. Zig 0.16 has no function colouring: any function taking `io: std.Io` is async, because the caller chooses concurrency via `io.async` / `io.concurrent`. Two rules keep that from silently degrading:

- Use **`std.Io.RwLock`, never `std.Thread.RwLock`** — the thread lock parks an OS thread and would stall a fiber scheduler.
- **Never hold a lock across an `Io` operation.**

The FFI owns its own `std.Io.Threaded` rather than ZIGMIGRATE's `global_single_threaded`, which supports neither concurrency nor cancellation.

## FFI boundary rules

- A node handle and callback context must stay valid until the callback runs. **Byte buffers need only survive the submitting call** — the library copies them, so a scoped Swift buffer is safe.
- Per-call configuration travels in `Options` and is copied into a per-call context. **Never write overrides onto shared backend state** — concurrent calls with different roots would race.
- `include/inferise_storage.h` is hand-written and kept honest by `src/header_test.zig`, which `@cImport`s it, links the real library, and compares enums, sizes, alignments, and offsets. Update both together.
- `src/module.zig` has a `comptime { _ = ffi; }` block. **Do not remove it** — without it the exports are never analysed and the shipped library has no symbols.

## Streaming, and the one remaining asymmetry

`streamTo` **is** exported (`inferise_storage_stream`) and Swift's `stream()` uses it, so a streamed read holds the backend's lock or file handle for the whole transfer and cannot tear. Atomicity is not durability: a create is torn-proof by construction, but only survives a crash when the caller passes `fsync` or calls `sync` afterwards. Do not reintroduce chunking built from repeated ranged reads — that was the earlier implementation and it could interleave with a concurrent writer.

`createFrom` streams the other way and is **not** on the C surface, deliberately. The file backend writes the reader straight into the temp file, so a Zig caller can store an asset larger than memory. Swift's `create(stream:)` drains into `Data` first — exactly what the Swift package always did — because a pull-callback across C buys nothing for a consumer that already has the bytes in an `AsyncThrowingStream`. Export it only if a Swift caller genuinely needs to write something it cannot hold.

## Building: the archive repack

`zig build` on Darwin can emit an archive whose member is not 8-byte aligned, which Apple's linker rejects outright. Whether it trips depends on the object's size, so it appears and vanishes as the library grows — it is not transient. `make build-zig` therefore re-archives with `libtool` (see the `repack` target). **Never link `zig-out/lib/*.a` without going through `make`**, or the Swift build will fail confusingly.

## Decisions worth not re-litigating

Condensed from the design record. Each was argued once; the rationale is what matters, not the sequence.

| Decision | Why |
| --- | --- |
| `Storage` root owns the backends; no `.shared` singletons | Zig has no lazy statics without a process-global allocator, and globals fight the ownership rules. The FFI holds the one process-global instance. |
| Direct-style core, callback adapter over it | Adaptation is cheap one way only: a callback wrapper over direct code is trivial, while a direct call over a callback core needs re-synchronisation. A callback core would also destroy `try` and the typed error set internally. |
| `std.Io.RwLock`, never `std.Thread.RwLock` | The thread lock parks an OS thread and would stall a fiber scheduler — silently converting an async library into a blocking one. |
| Plain error set; payloads are diagnostic only | The Swift consumer only bubbles errors up, so `reason`/`code` never had a reader. Codes appear once, at the C boundary. |
| `Application Support` is the portable token on all three platforms | One URL resolves correctly everywhere; per-platform tokens would make `container://` no better than `file://`. |
| `bundle://` via CoreFoundation, Darwin-gated | Real bundle search semantics rather than a directory approximation. Elsewhere the type keeps its shape and reports `Unsupported`, so the dispatch union stays exhaustive and the cross-compiles link. |
| `Environ` is an explicit capability on `Storage.init` | `std.Io` exposes no environment access at all, and `container://` must resolve a home directory. Passing it in also makes resolution hermetically testable. |
| Allocation comes from `self.allocator` | ZIGSTYLE forbids re-asking for an allocator in our own methods. Results are freed with the `Storage` allocator. |
| `Node` hosts the operations but takes `*Storage` per call | The address is the subject of the sentence, which is how the Swift wrapper already reads. A stored back-pointer was rejected: it ties a `Node` to one `Storage`'s lifetime, and `Node` is deliberately constructible without a `Storage`, able to outlive one, and shareable across threads. `Storage.backendFor` is public so `Node` can route through it. |
| The container and bundle backends' `file` borrow is bound in `backendFor`, not `init` | `init` returns `Self` by value and Zig does not guarantee the copy is elided, so `&self.file` taken there addresses the init frame and dangles the moment it returns — measurably, not theoretically. Binding on every dispatch costs two stores and keeps `Storage` movable. Do not "optimise" it back into `init`. |
| `build.zig.zon` is the version source of truth | One declaration, read by `build.zig`, the FFI, and `make tag` — nothing can drift. |
| No install; in-tree pkg-config; git-URL consumption deferred | Nothing is distributed yet, so nothing is installed. Revisit with a committed `.a` or a `.binaryTarget` when an external consumer exists. |
| The conformance suite is the only home for behavioural tests | Generic over the backend, so a change must hold on all four. Swift tests cover the boundary and must not duplicate it. |
| `enumerate` crosses as an iterator, not an array | Disk walks recursively, so one page can be arbitrarily large. |
| Swift keeps `StorageServiceProtocol` and the four services | Drop-in fidelity for existing callers. `StorageFormat`'s unimplemented cases and the unused `version` attribute were dropped instead. |
| Linux and Windows are compile-only | Catches the compile-time platform mistakes, which is most of them, at near-zero cost. |
| The C surface carries `content_type` and a write `limit` | Both existed in the byte layer but were missing from the FFI's request structs, so a caller-set content type was silently dropped and `write(length:)` could not be expressed. |
| Durability is a plain `fsync: bool`, last parameter on all five mutators | An options struct was rejected for the same reason `CreateOptions` was, and an enum is a type a caller has to learn for one bit. It is named `fsync`, not `sync`, because Zig forbids a parameter shadowing a container declaration and `Storage.sync` exists — the two cannot share a name. |
| A standalone `sync(node)` alongside the flag | A durability barrier that writes nothing, so a caller can batch unsynced writes and pay one device round trip instead of one per call. `memory://` and `bundle://` return success without acting, since neither can hold a pending write — a caller iterating mixed schemes never special-cases them. |
| `create` always replaces; there is no `replace` flag | Checking for an existing asset inside `create` could never be race-free — another writer can win between the check and the rename — so the guarantee was illusory. Ownership moves to the caller, who calls `exists` when it matters. This removed the flag from the Zig API, the C struct, and the Swift surface alike. |
| Syncing covers the file, never the parent directory | The `fsync` before the rename is what stops a half-written asset. A directory sync would only close a *lost-update* window, has no spelling in `std.Io.Dir`, and fails on Windows. `remove` therefore takes no `fsync` at all — a durable unlink is exactly the directory sync ruled out. |
| A failed `fsync` is its own error, `NotDurable` | Collapsing it into `Permanent` would make "the write failed" and "the write landed but may not survive" indistinguishable. It is deliberately off the `Transient`/`Permanent` retry axis: retrying an `append` that already landed appends twice. Which of the two happened is told by the *method*, not the code — `create` leaves the destination untouched, the in-place three do not. |
| Both JSON layers always sync | Configuration is precisely what must not be half-written after a crash, so `JsonFormat` and `StorageJSONFormat` pass `true` with no opt-out. |

**One finding worth keeping:** `std.Uri` is *more* permissive than `Foundation.URL` — raw spaces and unicode round-trip byte-for-byte — so the Swift package's "URL-hostile keys cannot round-trip" caveat does not carry over. The corollary is that `memory:///a b.json` and `memory:///a%20b.json` decode to the same path but are **different nodes**, because identity is the URL.

## Generated docs

`src/root.zig` exists **only so `zig build docs` has a root it can find**.
Autodoc roots a module at `root.zig`, or failing that at the source file whose
basename matches the artifact name (`std/std.zig` is the pattern) — see
`lib/docs/wasm/main.zig`. ZIGSTYLE requires our barrel to be `module.zig`, which
can never match, so without that sibling the generated site roots itself at an
arbitrary import and shows one type.

Nothing imports it; the library and CLI both go through the barrel. **Do not
delete it as dead code.** `make docs` builds and serves on `DOCS_PORT` (8080 by
default; override it when the port is busy).

## Documentation

Every function carries a `///` doc comment stating **what it does, not how**, and
**documents every parameter**. The contract belongs in the doc — "either the new
contents land or the previous ones survive", "the result cannot be torn by a
concurrent writer" — while the mechanism that delivers it belongs in a `//` comment
inside the body, next to the code it explains. Type-level docs are the exception: a
type's doc is the right place for its design rationale.

Parameters and returns follow each language's convention: a `/// - \`name\`: …`
list plus `/// - Returns:` in Zig, which has no formal syntax for either, and
`/// - Parameters:` / `/// - Parameter x:` / `/// - Returns:` in Swift. The
receiver (`self`) is never listed, and a `void` payload gets no `Returns` line —
"returns nothing" is noise, and the failure contract belongs in the summary.

## Style

Follow the shared style guides in `styleguide/`:

@styleguide/ZIGSTYLE.md

- **Read `styleguide/ZIGMIGRATE.md` before using any `std` API you have not verified against 0.16.0.** Never leave a deprecation warning behind.
- Swift follows `styleguide/SWIFTSTYLE.md`; SwiftLint runs `--strict` with zero violations, and its rules are never disabled — fix the code.
- `styleguide/` is a **separately cloned repo and is gitignored** — never edit or commit it.

**Three known `zlint` conflicts**, all resolved in-tree with a comment at the site:

- `unused-decls` rejects the scoped logger ZIGSTYLE mandates in files that never log, so it is omitted there.
- `case-convention` rejects `export fn` names the C ABI requires to be snake_case — `src/ffi.zig` carries a file-scoped `// zlint-disable case-convention`.
- `useless-error-return` rejects `MemoryIterator.next`, which cannot fail but must keep the error union: `FileIterator.next` does fail, `StorageIterator` dispatches to both, and the conformance suite calls `try it.next()` against whichever backend it was built with.

**Layout follows ZIGSTYLE's one-primary-type-per-file rule.** A supporting type may sit *above* its primary in the same file (`RangeLength` above `Range`, `LogLevel` above `Logger`, `MemoryEntry` above `MemoryBackend`) but never nested inside it, and never as a second primary — which is why the iterators and the option types each have their own file.

`zlint` only lints files tracked in a **git repo** — outside one it reports "0 files" and exits 0, a silent pass.
