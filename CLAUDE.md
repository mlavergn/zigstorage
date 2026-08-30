# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project

Zig Storage is a Zig 0.16.0 port of the Swift `InferiseStorage` SPM at `../swiftstorage`: byte storage over scheme-routed backends (memory, file, container, bundle, http/https) behind one interface, with a JSON format layer on top. It ships three stacked layers — the Zig library (`src/`), a C-FFI and header (`include/`), and a Swift wrapper (`Sources/InferiseStorage/`) that restores the SPM's `async` API.

**`../swiftstorage` is the behavioural spec.** Read `../swiftstorage/CLAUDE.md` and the relevant `Sources/InferiseStorage/*.swift` before changing semantics — error mapping and edge cases come from there. It is **left untouched** by this work.

**The Swift wrapper, not the Zig API, restores the Swift-facing shape.** Never contort the Zig layer to suit the boundary.

## Build / Test

Always drive builds through the Makefile — never raw `zig build` or `swift build`.

- `make validate` — the gate: clean → format → lint → build → test, across **both** toolchains. Run before considering a change done.
- `make linux` / `make windows` — cross-compile checks. **Not in `validate`**, so run them by hand at every milestone; they are the only Linux/Windows coverage this repo has.
- `make demo` — **serves the web demo** on a random port in the user range, or on `WEB_PORT` when that is set, and runs until interrupted. `make web` builds it without serving; `make run-demo` is the command-line walkthrough, and `make cli-demo` builds that without running it.
- **Neither demo is in `validate`**, and `zig build` alone compiles neither `cli/` nor `web/`. A break in either is invisible to the gate, so build them by hand after touching either directory — `make linux` and `make windows` do build both, which is the only place a platform mistake in them is caught. Their *tests* do run in `make test-zig`, but a test is not a compile of the executable.
- `swift build` alone does not work by design. The Swift package finds the static library through a pkg-config file that `zig build` generates into `zig-out/lib/pkgconfig`; the Makefile sets `PKG_CONFIG_PATH`. Nothing is installed outside the build directory.
- `zlint` and the Swift tools are invoked by absolute path under `/usr/local/inferise/`, not from PATH.
- **`make test-zig` starts a Python HTTP fixture** (`scripts/http_fixture.py`) and stops it afterwards, because the `http://` tests need a real server to talk to. The ephemeral port it binds reaches the tests through `ZIGSTORAGE_HTTP_FIXTURE_PORT`, so nothing is written into the tree and the tests depend on no working directory. Raw `zig build test` finds the variable unset and fails saying so rather than passing without having tested the request path — one more reason the Makefile is the entry point.

## Architecture

- **`Node` is the central type — everything drives from it.** Every operation is a method on it and names no storage at all (`node.read(.all)`). It is the only verb-bearing type in the library; nothing above it dispatches by scheme by hand.
- **Replacing an asset is a session.** `open` stages an empty replacement, `write`/`append` build it, `save` commits it by flushing and renaming in one step, `close` ends it without committing. There is no `create`. Outside a session the same mutators edit in place and `save` is a plain durability barrier — replacement through a session, editing in place.
- **There is no `Storage` type.** The scheme-to-backend mapping is one private `switch` inside `Node.backendFor`, called once from `Node.init`. A separate type for a single stateless `switch` with one caller was indirection without a subject.
- **A node owns its backend, but not the assets.** Every scheme's state outlives the node that reached it: `file://`, `container://` and `bundle://` keep theirs in the filesystem, and `memory://` keeps its store in one process-wide static. Two nodes at one address always see the same asset, including across the FFI.
- **An address is canonicalised at `init`, not kept verbatim.** Every escape is decoded on the way in and re-encoded on the way out by one rule, so `a b.json` and `a%20b.json` are one node. `node.url` is the canonical escaped spelling and the thing to store; `absoluteString()` is the decoded one and is display-only. Scheme and host are never absent — a text naming no routable scheme is `file://`, an empty authority is `localhost`.
- **Port and query are carried; userinfo and fragment are refused.** A network address keeps its port and its query, and both are part of the identity — no default port is synthesised, so `https://h/a` and `https://h:443/a` are two nodes over one resource. The **query is the one component never decoded**: folding `%26` into a bare `&` would re-spell one parameter whose value contains an ampersand as two, and only the server can interpret a query, so it is transmitted exactly as written. Userinfo and a fragment are `InvalidUrl` on every scheme — neither is ever transmitted, and silently dropping a credential surfaces later as a rejection the caller cannot explain — while a port or query on a *local* scheme is `InvalidUrl` too, since those resolve through the path and would otherwise let `file:///tmp/a?b=1` and `file:///tmp/a` be two nodes over one file. That last check is the only place the URL layer consults the scheme.
- **Dispatch is a closed tagged union**, not a vtable — adding a scheme cannot compile until every dispatch site handles it.
- **`src/conformance.zig` is the executable specification for the four *local* backends.** Generic over the backend, instantiated once per backend. Behavioural changes belong there and must hold for all four. `http://` is deliberately **not** enrolled: `enumerate` is unsupported, a non-zero `truncate` has no verb, and the ranged writes depend on server support, so the suite's assumptions do not hold — it gets focused tests against the Python fixture instead. Splitting the suite into a core and an extended half was rejected: it would buy coverage by making the specification conditional, which is what it exists not to be. Swift tests cover the FFI boundary only and must not duplicate it. It is **test-only**: its three callers are all `test` blocks, and because `runAll` is generic nothing is instantiated outside a test build, so none of it reaches the shipped archive. It sits in `src/` and is exported from the barrel only because that is the sole route a sibling test has to it.
- **`NodeAsync` is an adapter, not a second implementation.** Every operation forwards to the identical `Node` method.
- **The format layer sits on top of the byte layer** and must never become a backend.

## The web demo

`web/` is a demo server, not a library layer: it exists so the module can be
exercised by hand, and every route it serves is one call into `Node` or
`JsonFormat` with nothing of its own in between. `make demo` runs it.

- **It addresses `memory://`**, so a run owns nothing on disk and starts empty.
  That also makes it a live demonstration of the shared-store rule — every request
  builds its own `Node` at the same address and they all see one asset.
- **The page is embedded** with `@embedFile`, so the executable is the whole demo:
  no working directory, no asset path, nothing to install.
- **One connection at a time, loopback only, no TLS and no auth.** Serving
  sequentially keeps the demo's own behaviour out of the way; two tabs writing at
  once would show the library's concurrency rather than its storage semantics,
  which the conformance suite already covers.
- **`Request.head`'s slices die when the body is read.** `readerExpectContinue`
  reuses the buffer they point into, so the route's key and content type are copied
  before the body is drained. Getting this wrong produced a garbage key that
  surfaced as `OutOfMemory`, not as a crash — which is why it is stated here.
- **The port is random by default**, drawn from the IANA user range (1024–49151),
  so several demos can run side by side and a port left open by an earlier run is
  not the one the next one wants. `ZIGSTORAGE_WEB_PORT` pins it. The draw is from
  `io.random` rather than `randomSecure`: it only has to be unlikely to collide, and
  nothing about it is a secret. A collision surfaces as a bind failure at startup
  rather than as anything subtler.
- **It opens a browser at startup, best effort**, so the operator has no URL to copy
  out of the terminal. Launched after the banner, so a failure still leaves the
  address on screen, and a failure is never fatal — a headless host has no browser
  and the server is fine without one. `ZIGSTORAGE_WEB_OPEN=0` suppresses it, which
  is what a scripted or headless run wants. The launcher is reaped rather than left
  as a zombie for the life of the server.

**Disk access is a gate on `Handler`, and confinement itself is the library's.** The
demo hands each node's own backend a root and lets `FileBackend` enforce it, so
`web/` chooses the roots and decides when they are open, and nothing in `web/`
re-implements the containment rule. It had its own type for this once; when the rule
moved into the library there was nothing left in it but two paths and a bool, so it
folded into the handler.

- **Off until asked, server-side.** The page's checkbox calls an endpoint; it does
  not decide for itself. A control in a page is a convenience, never a boundary.
- **Reads and listing cover the working directory; writes and deletes are confined
  to `zigstorage-demo/` beneath it.** A demo that could `DELETE` any path under the
  directory it was launched from could delete the source tree that launched it, and
  a browser button is far too small a gesture for that.
- **The addresses it builds are relative**, so the root never appears in the URL and
  the library refuses an escape before any path is resolved. `Handler.confined` takes
  the root and the key together, because neither is usable alone: an address handed
  on without its root would resolve against the whole filesystem.
- **Two limits worth stating**, and they apply to the library's confinement too. A
  symlink inside the root that points outside it is followed, because refusing one
  needs a `realpath` that `std.Io.Dir` does not expose; and any local client that can
  reach the port can open the gate, so it guards against accident rather than against
  a hostile local process. Both are acceptable for a loopback demo and would not be
  for anything else.

## The five backends

`Scheme` is closed, and every scheme has exactly one backend — but not every backend has exactly one scheme: `http` and `https` are two tags over one type.

- **`memory://`** — a hash map under a reader-writer lock. Directories are implicit prefixes, so an empty directory cannot exist; the store never evicts. The map, the lock, and the allocator behind them are container-level statics on `MemoryBackend`; the *session* is an ordinary field, because it belongs to the node that opened it. `MemoryBackend.reset` empties the map and is for tests only.
- **`file://`** — the real filesystem. **Confinement is optional and opt-in**: an unrooted backend addresses the filesystem directly, and one built with `initRooted` (or narrowed later with `setRoot`) resolves every address *beneath* that root and refuses anything that would climb out. Rooted, `file:///notes.txt` means `<root>/notes.txt`, so the root never appears in the URL — the same arrangement `container://` uses, with the directory named by the caller rather than derived. Positional reads, so a slice of a huge file never loads the whole thing. A session stages into a sibling temp file and commits by renaming it.
- **`container://`** — resolves this application's own container and forwards to the file backend. The directory is never spelled in the URL: it is the platform's per-user data directory (`~/Library/Application Support`, `$XDG_DATA_HOME`, `%APPDATA%`) plus the application's identifier, so `container:///settings.json` lands in `~/Library/Application Support/com.example.App/settings.json`. The identifier is the main bundle's, falling back to the executable's name when the process has no bundle. **Sandboxing needs no branch** — a sandboxed macOS process is handed a `HOME` already inside `~/Library/Containers/<id>/Data`, so the one expression produces the sandbox path there too.
- **`bundle://`** — read-only, resolved through CoreFoundation `CFBundle`, so bundle search semantics are real rather than approximated. Every mutation reports `Unsupported`. A nested address falls back to a flat lookup at the resource root, because bundles often flatten resources.
- **`http://` / `https://`** — a remote endpoint over `std.http.Client`, and the only backend that is not a filesystem. It is closest to an object store: whole-object `PUT`, `Content-Range` partial writes where the server supports them, and no listing at all, so `enumerate` reports `Unsupported` and a non-zero `truncate` has no verb to become. **Two `Scheme` tags share one `HttpBackend`** — the tag is what the canonical address is rebuilt from, so folding them would spell every `https://` address as `http://`; the transport comes from the address, which is why there is no TLS flag anywhere. The client is process-wide and never torn down, on the same terms as `memory://`'s store.

**The session is the whole atomicity story on `http://`, and it costs nothing.** `open` stages an empty body in memory, `write`/`append`/`truncate` build it without touching the network, and `save` sends it as one `PUT` — so that request *is* the commit, a reader sees the previous contents or the new ones, and `close` discards a body that was never sent. The price is that the body is held whole before it goes, exactly as `memory://` does and unlike `file://`: an asset larger than memory cannot be written this way. Outside a session the same mutators act on the resource directly, and `save` succeeds without acting because nothing is pending.

**Joining onto a root confines nothing on its own — `FileBackend.isConfined` is the rule that does.** A path is *not* normalised on the way in: `..` survives canonicalisation, and `%2e%2e` decodes into one, so a root plus a naive join hands the operating system a way straight back out of the subtree. Every rooted scheme therefore runs the same check before it joins — a confined `file://`, `container://` over its derived directory, and `bundle://` for defence in depth — and an address that would escape is `InvalidUrl` rather than a resolved path. It is public on `FileBackend` for the same reason `mapError` is: the siblings that own one need it.

This was a real hole, not a hypothetical: before the check, `container:///../../etc/passwd` under a container of `/tmp/pinned` resolved to `/tmp/pinned/../../etc/passwd`, which the OS reads as `/etc/passwd`. The container did not contain.

**A trailing slash is an ordinary address on `http://`.** `isDirectory` still reports true for one, but this is the one backend that does not refuse the byte operations on it — `GET https://host/docs/` is a real request, and refusing it would block a legitimate URL to preserve a filesystem concept a remote endpoint does not have. `enumerate`, the operation the distinction routes to, is `Unsupported` here regardless, so `isDirectory` is advisory on this backend and load-bearing on the other four (`conformance.zig`'s `directoryAddressIsRejected` binds them).

**Reads follow up to three redirects; the mutations never do** — a request carrying a body is not repeatable, so a `PUT` or `DELETE` reaches the address it names or fails, which is what stops a write landing somewhere the caller did not choose. A redirected read leaves `node.url` alone, so identity and content diverge for that call rather than the address drifting.

**Status mapping is the backend's boundary.** `404`/`410` → `NotFound`, `401`/`403` → `Permission`, `409`/`412` → `AlreadyExists`, `408`/`429`/`502`/`503`/`504` → `Transient`, and everything else `Permanent` — with two deliberate exceptions. `501` is `Unsupported`, because "not implemented" is wholesale what that means, while `405` stays `Permanent`, because refusing a verb on one resource says nothing about the backend. And `416` on a ranged read resolves to an **empty result**, not an error, because reading past the end is empty on every other backend.

**A request is unbounded unless a caller asks otherwise**, via `Options.timeout_ms` or `HttpBackend.timeout_ms`; `0` means no bound and is the default everywhere — so an operation against a server that accepts a connection and then stalls **blocks indefinitely** until someone sets one. That is the caller's choice to make, but it has to be a choice rather than a surprise, which is why it is stated in the header and the README as well as here. The bound covers the whole exchange rather than just the connect, because a server that accepts and then stalls is the failure it is bought for — `std.http.Client` offers no timeout on the path `request()` takes, so it is built from `io.concurrent` plus `Io.Event.waitTimeout`. That costs one unit of concurrency per bounded request, and a request that cannot get one fails `Transient` rather than quietly running unbounded. A deadline that expires mid-`PUT` reports `Transient` for a session commit, which is safe to repeat, and `NotDurable` for an in-place mutation, which is not.

## The format layer

`JsonFormat` offers whole-file `load`/`save` plus partial-key `getKey`/`setKey`, each with a `*Data` variant taking and returning JSON rather than a typed value — that is what the C surface exports. Several stores share one file and each owns one top-level key. Swift's `StorageJSONFormat` is a **translator, not a second implementation**: it forwards to the `*Data` entries through `inferise_storage_json_*` and keeps only `Codable` ↔ `Data`, which is Foundation's and cannot move. It keeps the Swift package's `loadKey`/`updateKey` spelling for drop-in fidelity. **Best-effort throughout**: a missing, corrupt, or undecodable asset resolves to null rather than an error, and callers substitute their own default instead of handling errors — a deliberate divergence from the byte layer's typed errors, matching the Swift package. Output is byte-stable and diffable, with sorted keys, so re-saving unchanged values reproduces identical bytes.

**One thing best-effort does not extend to: `setKey` refuses to write when the asset could not be read.** It rewrites the whole document, so "no document yet" and "the document could not be read" have to stay distinct — an absent or non-object asset resets, while a permission or resource failure returns false and leaves the file alone. Collapsing the two would drop every sibling key on a failure that says nothing about their contents. `readObject` is what draws that line, and `load`/`getKey` still map everything to null because they write nothing. Swift reaches the same rule through the C surface rather than restating it — its own version collapsed the two, which is a defect the Swift package still has.

## Platform caveats

- **`created` is null for `file://`.** The platform stat the core uses carries no creation time; `modified` is fully populated. A documented divergence from the Swift package.
- **A Windows commit is not atomic.** POSIX `rename` replaces atomically; Windows needs the destination unlinked first, leaving a window.
- **On Darwin, syncing is `fsync(2)`, not `F_FULLFSYNC`.** The bytes reach the device but not through its own write cache, so the guarantee is "survives a crash", not "survives power loss". `std.Io` exposes no `fcntl`.
- **CoreFoundation bindings are hand-declared.** No standard-library bindings exist, so nothing cross-checks the signatures at compile time — a wrong signature is a runtime crash, not a compile error. Keep the declared set minimal and release every `Create`/`Copy` result exactly once.

## Deliberately not built

**Proxies are not supported.** `std.http.Client` would honour `http_proxy`/`https_proxy` for nearly free — `connect()` already implements the CONNECT tunnel and the plain-proxy fallback — but the FFI passes an empty `Environ`, for the same reason `container://` resolves from an explicit root, so environment-driven proxies would work for a Zig caller and be inert for every C and Swift one. The cost is worth stating plainly: **on a network that requires a proxy, every `http://` operation fails at connect**, and that maps to `Transient`, inviting a retry that cannot succeed.

`move`, compare-and-swap, explicit directory operations, an S3 backend, and every serialization format except JSON. These are deferred in the Swift package and stay deferred here. `StorageFormat`'s unimplemented cases and the unused `version` attribute were dropped rather than carried.

## Concurrency

The Zig core is **async and thread-safe**. Zig 0.16 has no function colouring: any function taking `io: std.Io` is async, because the caller chooses concurrency via `io.async` / `io.concurrent`. Two rules keep that from silently degrading:

- Use **`std.Io.RwLock`, never `std.Thread.RwLock`** — the thread lock hardcodes OS-thread parking, so no choice of `Io` could ever make it non-blocking. The `Io` lock defers to whatever implementation is installed, which is also what makes it cancellable.
- **Never hold a lock across an `Io` operation** — with exactly one deliberate exception, below. The case that does not look like I/O is the clock: `std.Io.Clock.real.now` dispatches through the `Io` vtable like everything else. `MemoryBackend` therefore reads the timestamp *before* taking the lock and passes it into `refresh`/`insert`, which is why neither takes an `io`.

**`memory://`'s lock is on the store, not the backend.** It guards the shared map, so it belongs with it. The consequence is that `memory://` operations serialise process-wide rather than per node — a session on one node blocks reads on every other. Bounded rather than free: the operations are short. **A waiter is not free** — on `std.Io.Threaded`, which is what the FFI installs, `std.Io.RwLock` parks a pool thread like any other blocking wait.

**A session is serialised, and `FileBackend.lock` is the one exception to the rule above.** A node's session state is mutable and shared by every call against that node, so two operations overlapping on one node would race it — concurrent appends losing the length update, or a `close` shutting the temp file while an append still writes to that descriptor, which then lands in whatever file inherits the number. Both backends therefore take their lock across the whole session branch, and on `file://` that necessarily spans the write itself. It is allowed there because serialising is the semantics rather than a workaround, not because waiting is cheap: on `std.Io.Threaded` a waiter parks a pool thread, so a long session on one node costs a thread for every operation queued behind it.

The guarantee is **memory safety, not ordering**: overlapping appends no longer corrupt anything, but which one lands first is still undefined, exactly as for two `write(2)`s to one descriptor. Building a body in a known order remains the caller's job, which is what the chaining rule below is for. `isOpen` stays deliberately unlocked — advisory, and stale on return either way — and `deinit` discards without the lock, since a backend being destroyed while still in use is beyond rescuing.

The FFI owns its own `std.Io.Threaded` rather than ZIGMIGRATE's `global_single_threaded`, which supports neither concurrency nor cancellation.

## FFI boundary rules

- A node handle and callback context must stay valid until the callback runs. **Byte buffers need only survive the submitting call** — the library copies them, so a scoped Swift buffer is safe.
- **Releasing a handle never depends on the library being initialised.** `inferise_storage_node_free` and `inferise_storage_enumerate_close` work after `inferise_storage_deinit`, because the allocator is process-wide and outlives the runtime. Gating them on it would strand the handle — and, for a disk walk, its open directory handle — rather than protect anything. That is why `Runtime.allocator` takes no receiver.
- **The `Io` outlives the runtime too, and for the same reason.** Freeing a node runs `Node.deinit` → `close` → the backend's session lock, and `std.Io.RwLock` reaches through the `Io` the node captured at `init`. Shutting the worker pool down in `inferise_storage_deinit` therefore made the one call that must always work into a use-after-free. `Runtime.threaded` is a process-wide static that is started once and never torn down, and `Runtime.io()` takes no receiver — the allocator rule above, applied to the second capability a handle holds.
- **The runtime is taken by a call, not merely read.** `acquireRuntime`/`releaseRuntime` bracket every entry point that touches it, and `inferise_storage_deinit` clears the pointer under the guard and then waits for the count to drain. The guard alone was not enough: a call read the pointer and kept using it across submission, so `deinit` could destroy the runtime underneath one already in progress. The count covers the submission window only — past that the operation is in the group, and `NodeAsync.deinit` is what waits for it.
- **`Options` carries `timeout_ms`, and adding it was an ABI change**: the struct is mirrored in `include/inferise_storage.h` and compared field-by-field by `src/header_test.zig`, so the three move together or the test fails. Unlike the two pointer fields, it is applied **unconditionally** — zero is a real value meaning "no bound", so there is no spelling of "leave it alone", and a supplied options struct therefore describes the call in full.
- Per-call configuration travels in `Options` and is written onto **the node's own backend** by `applyOverrides`. That is safe only because a node owns its backend — there is no shared state left for two calls to race over. The values are copied, because a session spans several calls and the caller's C string does not.
- **Identity and the address components cross the boundary; Swift rebuilds none of them.** `inferise_storage_node_equals`, `_hash`, `_url`, `_absolute_string`, `_scheme`, `_host`, `_path`, `_is_directory` and `_inferred_content_type` are what `StorageNode` answers from. Comparing a Foundation `URL` in Swift would drift from the core the moment canonicalisation changed; forwarding makes drift impossible rather than unlikely. Each returns a pointer borrowed until the node is freed, and Swift copies at every access — a cache would be exactly the Swift-side state this removes.
- **The format layer crosses as documents, not typed values.** `JsonFormat.load`/`save`/`getKey`/`setKey` are generic over a Zig type, which has no C spelling, so `inferise_storage_json_*` take and return JSON text instead. A consumer encodes its own values and still reaches this layer's rules — sorted-key output, best-effort reads, and `setKey`'s refusal to write a document it could not read. The `*Data` entries delegate to the same helpers as the typed ones, and a test asserts the two produce byte-identical output; that test is what stops the two from drifting into separate implementations.
- **The JSON entries are best-effort, unlike every other operation.** A missing, corrupt, or unreadable document completes `ok` with null bytes rather than an error code, matching the Zig layer, so a caller substitutes its own default instead of branching on failure.
- `inferise_storage_memory_reset` empties the shared `memory://` store and is **for tests**. It is destructive to every live node in the process, which is why the Swift suite does not call it: the tests run in parallel, and it deleted assets other cases were still using.
- `include/inferise_storage.h` is hand-written and kept honest by `src/header_test.zig`, which `@cImport`s it, links the real library, and compares enums, sizes, alignments, and offsets. Update both together.
- `src/module.zig` has a `comptime { _ = ffi; }` block. **Do not remove it** — without it the exports are never analysed and the shipped library has no symbols.

## Streaming, and the one remaining asymmetry

`streamTo` **is** exported (`inferise_storage_stream`) and Swift's `stream()` uses it, so a streamed read holds the backend's lock or file handle for the whole transfer and can never straddle a commit. Atomicity and durability arrive together, at the commit: a session's flush and rename are one step, so a reader sees the previous contents or the new ones and never a partial asset. The in-place mutations are neither, and `save` with no session open is what makes them durable. Do not reintroduce chunking built from repeated ranged reads — that was the earlier implementation, and a rename between two of them would splice the old contents onto the new.

**The isolation a streamed read gives is against a commit, not against every writer.** `memory://` streams under the store's read lock, so nothing can change underneath it. On disk the transfer holds one descriptor, which is what keeps a rename from splicing — but `write`, `append`, and `truncate` from another node reach the same inode through a descriptor of their own and can land partway through. Do not restate this as "cannot be torn by a concurrent writer"; that claim was wrong for `file://` and is the sort of thing a caller builds on.

**The core never holds the asset whole; Swift's `stream()` can.** Chunks arrive on a C callback, which has no way to apply back-pressure, so the `AsyncThrowingStream` buffers `.unbounded` — the only correct policy, since a bounded one would silently *drop* chunks and hand back a corrupt body rather than a slow one. A consumer slower than the backend accumulates the difference in memory, and bounding it for real needs a pause on the C surface that does not exist. Abandoning the stream cannot stop a transfer in flight either; what it does is stop chunks being copied, which the chunk callback detects from the yield result.

`streamFrom` is its corollary in the Zig API: it drains a `std.Io.Reader` into a session a page at a time, so neither direction ever holds the whole body. The chunk is `std.heap.page_size_min` because the staging buffer is a stack array — comptime-known, since a stack array cannot be sized by the runtime `pageSize()`. It is **composed from `open`/`append`/`save` rather than dispatched to a backend**, deliberately — a backend-level version would hold its lock for the whole transfer to mirror `streamTo`, and that lock is process-wide for `memory://`, so a slow or stalled source would freeze every `memory://` operation in the process. Draining through `append` takes the lock per chunk instead. It has no C export: a `std.Io.Reader` has no C spelling, and the session below is what a C caller uses instead.

Writing streams the other way through a **session**, which is on the C surface in full: `open`, then repeated `append`, then `save`. No call sees the whole body, so an asset larger than memory can be stored — including from Swift, whose `replace(stream:)` appends each chunk as it arrives rather than draining into `Data` as the Swift package did. **Across C the three calls must be chained**, each submitted from the previous one's completion: submissions run concurrently, so back-to-back calls may run in either order. Swift's `await` supplies that ordering.

## Building: the archive repack

`zig build` on Darwin can emit an archive whose member is not 8-byte aligned, which Apple's linker rejects outright. Whether it trips depends on the object's size, so it appears and vanishes as the library grows — it is not transient. `make build-zig` therefore re-archives with `libtool` (see the `repack` target). **Never link `zig-out/lib/*.a` without going through `make`**, or the Swift build will fail confusingly.

## Decisions worth not re-litigating

Condensed from the design record. Each was argued once; the rationale is what matters, not the sequence.

| Decision | Why |
| --- | --- |
| `file://` takes an optional root, and every rooted scheme is confined | Reversed from "no configured root and no sandbox". Confining a subtree is the basis of how a container works, and the library already had the idea — `container://` resolves beneath a derived directory and `ContainerBackend.initRooted` pins an explicit one — so `file://` was the odd one out, and every consumer wanting it had to rebuild it outside the library. It is opt-in, so an unrooted backend behaves exactly as before. The same change closed a real hole: joining onto a root confined nothing, because a path is never normalised on the way in, so `container:///../../etc/passwd` escaped its own container. |
| No `.shared` singletons anywhere | Zig has no lazy statics without a process-global allocator, and globals fight the ownership rules. Nothing is shared: each node manufactures the backend it needs. |
| The scheme-to-backend `switch` lives on `Node`, not its own type | It was a `Storage` type holding no state, with one method and one caller — a name to learn for an indirection that bought nothing. As a private `Node.backendFor` it sits beside its only use, and same-file tests still reach it. |
| Direct-style core, callback adapter over it | Adaptation is cheap one way only: a callback wrapper over direct code is trivial, while a direct call over a callback core needs re-synchronisation. A callback core would also destroy `try` and the typed error set internally. |
| `std.Io.RwLock`, never `std.Thread.RwLock` | The thread lock hardcodes OS-thread parking and is not cancellable, so it would fix the library as blocking whatever `Io` a host installed. The `Io` lock defers to the implementation — on `Threaded` it still parks a pool thread, but on a fiber- or io_uring-driven `Io` it would not, and that option stays open only if nothing below reaches for the thread primitive. |
| Plain error set; payloads are diagnostic only | The Swift consumer only bubbles errors up, so `reason`/`code` never had a reader. Codes appear once, at the C boundary. |
| The container directory is derived, never spelled in the URL | The old `Application Support` token made the caller name a directory the platform already dictates, and put nothing between two applications writing the same path. Deriving it — per-user data directory plus application identifier — keeps one URL resolving correctly everywhere and makes collisions impossible, while a per-platform token would have made `container://` no better than `file://`. |
| Sandboxing gets no detection branch | A sandboxed macOS process is handed a `HOME` already inside its container, so `$HOME/Library/Application Support/<id>` *is* the sandbox path. Detecting the sandbox and rebuilding the long form by hand would be a second spelling of the same directory that can only ever disagree with what the OS actually gave the process. |
| The container override replaces the directory outright | An override that had the identifier appended beneath it would still read the bundle or the executable, so a test could not pin the whole path — and the seam exists precisely so tests never touch the real Library. |
| `bundle://` via CoreFoundation, Darwin-gated | Real bundle search semantics rather than a directory approximation. Elsewhere the type keeps its shape and reports `Unsupported`, so the dispatch union stays exhaustive and the cross-compiles link. |
| `Environ` is an explicit capability on `Node.init` | `std.Io` exposes no environment access at all, and `container://` must resolve a home directory. Passing it in also makes resolution hermetically testable. |
| Allocation comes from `self.allocator` | ZIGSTYLE forbids re-asking for an allocator in our own methods. Results are freed with the allocator the node was built with. |
| `Node` owns the backend its scheme names, built at `init` | The address is the whole sentence — `node.append(bytes)` — and nothing else appears in it. The scheme in the URL is what selects the backend, so nothing extra has to be supplied or threaded through. The field is not optional: every address routes somewhere, because one naming no routable scheme is a `file://` address. |
| The address is frozen at `init` | The URL is the identity, so a setter would silently turn one node into a different one while every existing reference kept pointing at it — and `eql`/`hash` would start disagreeing with themselves. It also selects the backend, so readdressing would mean rebuilding that too. |
| `memory://` shares one process-wide store | Reversed from per-node isolation, which was the one place an address alone did not name an asset — two `StorageNode`s at one URL never saw each other, unlike every other scheme and unlike the Swift SPM's `.shared` singleton. The map, lock, and allocator are container-level `var`s on `MemoryBackend` rather than a separate store type: the type existed only to hand tests a private instance, and its cost was a second exported name for state that has exactly one instance in production. |
| The store's allocator is not the node's | The store outlives every node, so anything it keeps has to. `self.allocator` is for results the caller frees; `self.store.allocator` is for what the store keeps — including a session's staged buffer, so committing can still hand the buffer over rather than copy it. Getting one wrong is a cross-allocator free, which is why this split is the review focus of that file rather than the sharing. |
| One lock, static, not one per backend | The lock guards the shared map, so it lives beside it; leaving a second lock on each backend for its session would have needed an ordering rule for the one operation that takes both. The cost is that `memory://` now serialises process-wide rather than per node, which is real but bounded — the operations are short. It is not free: on `std.Io.Threaded` every waiter parks a pool thread. Losing the private-store seam also cost the suite its leak checking of map allocations, so a test that empties the map must `reset` *first* to be sure of what it is measuring. |
| An address is canonicalised at `init` | `memory://` keyed on the raw URL text while every other backend resolved through the decoded path, so `a b.json` and `a%20b.json` were one asset on disk and two in memory. Canonicalising on `Node` fixes it once for every backend rather than per backend, and keeps the key a valid URL so `enumerate` can keep yielding stored keys directly. |
| Scheme and host are defaulted, never absent | An address that names neither still names something. The cost is that an unroutable scheme is no longer rejected: `s3://bucket/key` resolves as a `file://` address rather than erroring, so a typo'd scheme reaches the filesystem. Taken deliberately in exchange for `Node.backend` and `Node.scheme()` losing their optionality. |
| Identity crosses the FFI rather than being rebuilt in Swift | `StorageNode`'s `==` and `hash(into:)` compared a Foundation `URL`, which would drift from the core the moment canonicalisation changed. Forwarding to `inferise_storage_node_equals`/`_hash` makes drift impossible instead of unlikely. The same reasoning took `scheme`, `host`, `path`, `isDirectory` and `inferredContentType` off Foundation — the last of which now answers from Zig's table rather than `UTType`. |
| `ContainerBackend` and `BundleBackend` own their `FileBackend` by value | With nothing shared to borrow one from, and owning it outright removes the interior pointer entirely — along with the dangling-on-move failure that a borrow taken in `init` produced, and the per-dispatch rebinding that worked around it. A file backend is one allocator field, so a private copy is free. |
| A session's temp file is randomly named and created exclusively | The name is a sibling of the destination, so anything predictable can be pre-created by whoever can write to that directory — as a symlink, which the open would follow and write through. The process-wide counter orders names within a process but repeats across them, since every process starts at zero, so randomness is what actually prevents collision and guessing. `.exclusive = true` turns a collision into a retry instead of two writers silently sharing one temp file. |
| A store insert populates the node *before* the map takes the entry | Populating afterwards leaves a failure unable to unwind: the `errdefer`s would release key, path, and buffer that the store already points at, double-freeing at `deinit`. Ordering the fallible steps so the insert is last is what makes the unwind correct. |
| A committed session hands its buffer over rather than copying it | The session already built the whole body; copying it into the store would hold two of them at once, for no gain. |
| `Node` operations take a pointer to the backend, never a copy | A backend holds live state — `memory://` holds a staged session inline — so `switch (self.backend)` on a copy applies writes to a temporary and loses them. This was caught as a leak; the symptom of getting it wrong is silent data loss, not a compile error. |
| `build.zig.zon` is the version source of truth | One declaration, read by `build.zig`, the FFI, and `make tag` — nothing can drift. |
| No install; in-tree pkg-config; git-URL consumption deferred | Nothing is distributed yet, so nothing is installed. Revisit with a committed `.a` or a `.binaryTarget` when an external consumer exists. |
| The conformance suite is the only home for the local backends' behavioural tests | Generic over the backend, so a change must hold on all four of them. `http://` is excluded rather than the suite being made conditional — see the carve-out above. Swift tests cover the boundary and must not duplicate it. |
| `enumerate` crosses as an iterator, not an array | Disk walks recursively, so one page can be arbitrarily large. |
| A disk walk percent-encodes the URLs it yields | A filename is arbitrary bytes and a URL is not. Emitting `entry.path` verbatim meant a file called `a#b.json` was yielded as `file:///dir/a#b.json`, which parses as `/dir/a` plus a fragment — so the enumerated address named a *different* file, and `remove` on it would have deleted that one. `?` and `%` fail the same way. Only the disk walk needs this; the memory snapshot yields the keys a caller supplied, which were URLs already. |
| One `NodeIterator` with two variants, not three iterator types | The old union was keyed by scheme, so it carried four tags for two behaviours — `container://` and `bundle://` resolve to real paths and were literally the file walk. Collapsing it also let every backend return the same type, which is what lets `Node.enumerate` dispatch with `inline else` like the twelve operations beside it, instead of a hand-written tagged switch. |
| Every Zig capability is exported, even where C cannot express its shape | The Swift wrapper is a passthrough or it is a second implementation; there is no third option. `isEmpty` and the whole format layer were missing, so Swift had reimplemented both — including `setKey`'s subtle read-failure rule, in two places that nothing compared. Exporting them as documents rather than typed values is what makes one implementation reachable from both sides. |
| Swift keeps `StorageServiceProtocol` and its per-scheme services | Drop-in fidelity for existing callers. `StorageFormat`'s unimplemented cases and the unused `version` attribute were dropped instead. |
| Linux and Windows are compile-only | Catches the compile-time platform mistakes, which is most of them, at near-zero cost. |
| The C surface carries `content_type` and a write `limit` | Both existed in the byte layer but were missing from the FFI's request structs, so a caller-set content type was silently dropped and `write(length:)` could not be expressed. |
| A range length is a plain `u64` saturating at `Range.unlimited` | A tagged `unlimited` reads better in isolation, but both boundaries already spell "to the end" as a sentinel — Swift as `Int64.max`, C as `limit` plus `has_limit` — so the union bought purity only in the middle layer and cost a `switch` at five sites. `@min(length, available)` is the whole of the arithmetic once the sentinel saturates. |
| Two `Scheme` tags, one `HttpBackend` | `Backend` is `union(Scheme)`, so each scheme needs a variant — and the tag is what `canonicalUrl` writes back, so one shared tag would spell every `https://` address as `http://`. The backend reads its transport from the address, so one type serves both and every `inline else` dispatch site routes them with no edit. |
| The `http://` session commits in one `PUT` | HTTP has no partial-write verb but does have whole-object `PUT`, which *is* what a commit is. Staging locally and sending once makes atomicity free — nothing is visible until the request lands, and `close` discards a body never sent. The price is holding the body whole, which `memory://` already does. |
| The HTTP client is process-wide | A connection pool and a certificate bundle that did not outlive one request would be neither. Never torn down, because `Client.deinit` asserts no connection is in use and a backend being dropped says nothing about other nodes — the same reasoning as `Runtime.threaded`. |
| The timeout is hand-built and covers the whole exchange | `std.http.Client` has no timeout on the path `request()` takes: `RequestOptions` carries none, and `ConnectTcpOptions.timeout` is unreachable from `request`. A connect-only bound would also miss a server that accepts and then stalls, which is the failure a timeout is bought for. `io.concurrent` plus `Io.Event.waitTimeout` costs one unit of concurrency, and only when a bound was actually asked for. |
| `http://` stores the `ETag` header verbatim | Quotes and any `W/` prefix are part of the entity tag per RFC 9110, and a value stripped of them cannot be handed back to a server in a conditional request. The consequence is that `node.etag` is **not comparable across schemes** — `file://` synthesises one from size and mtime, `memory://` a decimal timestamp — so it answers "has this changed" for one asset, never "are these two the same". |
| The query is carried verbatim, never decoded | Decoding then re-encoding folds `%26` into `&`, re-spelling one parameter as two — the `%2F` hazard the path already documents, but changing what the server parses rather than which file is named. The library never reads a query, so transmitting it unchanged is the only correct handling. |
| Userinfo, fragments, and local-scheme ports/queries are refused | Each was silently dropped, which made two addresses name one asset while reading as different nodes. Refusing turns an aliasing bug into an error at the one point it is cheap to catch. It is a **break**: `file:///tmp/a?b=1`, `memory:///a#b.json`, and `file://user@host/p` all resolve today and now fail at `init`. |
| The HTTP test fixture is Python, out of process | Covering the request path needs a real server, since `std.http.Client` has no seam to intercept — but a storage library is no place to keep an HTTP server, even test-only. `scripts/http_fixture.py` is stdlib-only, binds an ephemeral port, and publishes it for the tests to find. |
| No durability flag anywhere; `save` is the whole story | The flag was one bit on five signatures that a standalone barrier already expressed. `save` writes nothing and only makes landed writes durable, so a caller batches several mutations behind one device round trip instead of paying per call. `memory://` and `bundle://` return success without acting, since neither can hold a pending write — a caller iterating mixed schemes never special-cases them. |
| The session terminators are `save` and `close`, not `save` and `abort` | Ending a session a caller decided not to keep is ordinary, not a failure, and `abort` framed it as one. `close` also states the guarantee that matters: it is the one terminator that cannot touch the asset. |
| No `create`; replacement is `open` → `append` → `save` | `create(bytes)` bundled two things a caller may want separately — supplying a whole body, and replacing atomically — and duplicated `append`'s parameter while doing it. Splitting them puts the commit point in the caller's hands and lets the body be built incrementally, so an asset larger than memory needs no separate streaming entry point. |
| The commit is `save`, and it flushes before it renames | Atomicity and durability are not separable here. Renaming first and flushing after leaves a window where a crash lands the destination pointing at a file whose data blocks were never written — the new contents absent and the old ones already replaced, which is exactly what the contract forbids. So the order is fixed and there is no opt-out. |
| A session stages empty rather than inheriting the asset | Otherwise `open` + `append` would extend the existing body, and every whole-asset write would have to remember to `truncate(0)` first. Editing what is there is what the in-place mutations are for. |
| A session always replaces; there is no `AlreadyExists` guard | Checking for an existing asset at the commit could never be race-free — another writer can win between the check and the rename — so the guarantee was illusory. Ownership moves to the caller, who calls `exists` when it matters. |
| Syncing covers the file, never the parent directory | The flush before the rename is what stops a half-written asset. A directory sync would only close a *lost-update* window, has no spelling in `std.Io.Dir`, and fails on Windows. `remove` is therefore not durable at all — a durable unlink is exactly the directory sync ruled out. |
| A failed flush is its own error, `NotDurable` | Collapsing it into `Permanent` would make "the write failed" and "the write landed but may not survive" indistinguishable. It is deliberately off the `Transient`/`Permanent` retry axis: retrying an `append` that already landed appends twice. Which of the two happened is told by what was in flight — committing a session leaves the destination untouched, while flushing in-place mutations means they have already landed. |
| Both JSON layers write through a session | Configuration is precisely what must not be half-written after a crash, so `JsonFormat.replace` and Swift's `replace(data:)` stage and commit rather than mutating in place, discarding the session if any step fails. |
| Per-call FFI overrides write onto the node's own backend | The per-call backend instances existed to stop two calls with different roots racing over shared state. A node owns its backend, so there is no shared state left — and a per-call instance actively broke sessions, since the session died with the call that opened it. The override values are copied so they outlive the call. |
| Overlapping session calls block, rather than returning a "busy" error | Both stop the corruption; only one is usable. An error pushes retry onto the caller for a condition the library can just absorb, and it would make an unchained `save` *fail* instead of waiting for the appends ahead of it. Neither option gives ordering — that is the caller's, exactly as for two `write(2)`s to one descriptor — so the error bought a second failure mode and no guarantee. The cost is that `close` is now as slow as whatever it waits for. |

**Two findings worth keeping.** `std.Uri` is *more* permissive than `Foundation.URL`: it accepts a raw space where Foundation rewrites it, so an address that reaches the core through Swift has already been normalised once. `Foundation.URL` also rewrites a stray `%` to `%25`, which is why the core's malformed-escape rejection is unreachable from Swift and is tested on the Zig side only.

Both spellings of one address are now **one node** — they decode to the same path and canonicalise to the same URL. That reverses the earlier finding, which recorded them as distinct because identity was the raw URL text.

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
contents land or the previous ones survive", "the result can never straddle a
commit" — while the mechanism that delivers it belongs in a `//` comment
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

**One deliberate ZIGSTYLE deviation.** The guide has `init`/`deinit` "typically" emit an `@src()` entry trace; this codebase emits none. `@src().file` and `@src().line` are used heavily, but only on the diagnostic path — where a log line carries information — rather than on entry. Tracing every `init`/`deinit` here would be pure noise (most are a single struct literal) and would force a scoped logger back into the files that omit one precisely because they never log, which is the `unused-decls` conflict below. Keep diagnostics on the failure path.

**`_ = self;` on a backend operation is required, not a leftover.** The thirteen
operations dispatch through `Backend` with `inline else`, so every variant's method
has to take the same shape whether or not it reads the instance — `BundleBackend.isOpen`,
`MemoryBackend.streamTo` and `remove`, and `HttpBackend.enumerate` all discard it.
ZIGSTYLE's "a static method needing no instance still lives inside the struct" applies
to *helpers*, which is why the ones that could go static did; these cannot, because
the union call site names them uniformly. Do not "fix" them.

**Three known `zlint` conflicts**, all resolved in-tree:

- `unused-decls` rejects the scoped logger ZIGSTYLE mandates in files that never log, so it is omitted there.
- The same rule reaches the `std` import ZIGSTYLE puts first in every file: `src/backend.zig` names nothing from `std` — it is one union over types the barrel already re-exports — so the import would be an unused declaration. The file opens on `module.zig` instead. Every other file imports `std` first as the guide has it.
- `case-convention` rejects `export fn` names the C ABI requires to be snake_case — `src/ffi.zig` carries a file-scoped `// zlint-disable case-convention`.

A third, `useless-error-return`, is gone: it flagged the memory walk's `next`, which cannot fail. Now that the snapshot is a variant of `NodeIterator` rather than its own public type, its `next` returns a plain optional and only the union's `next` carries the error union — the suppression was a symptom of the split, not of the rule.

**Layout follows ZIGSTYLE's one-primary-type-per-file rule.** A supporting type may sit *above* its primary in the same file — `DiskWalk` and `Snapshot` above `NodeIterator`, `LogLevel` above `Logger`, `MemoryEntry` above `MemoryBackend`, `DecodedComponent` above `Node`, `StagedWrite` above `FileBackend`, `CoreFoundation` and `ResourceKey` above `BundleBackend` — but never nested inside it, and never as a second primary. Test fixtures (`TempDirectory`, `Settings`) are the exception and sit *below* the unit-test divider, with the tests they serve.

**`src/ffi.zig` is the one file with no primary type**, and deliberately: it is the C surface, so every `extern struct` in it — `Options`, `Result`, `Attributes`, `ReadRequest`, `WriteRequest` — is a distinct part of the ABI rather than a helper for one type. Grouping them by the header they mirror is what keeps the file and `include/inferise_storage.h` reviewable side by side.

**Within a struct, public API comes before private helpers**, per ZIGSTYLE's `init`, `deinit`, public, private ordering. `FileBackend.mapError` is public because the disk walk in `NodeIterator` calls it, so it belongs with the public run rather than among the helpers.

`zlint` only lints files tracked in a **git repo** — outside one it reports "0 files" and exits 0, a silent pass.
