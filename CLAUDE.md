# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project

Zig Storage is a Zig 0.17.0 port of the Swift `InferiseStorage` SPM: byte storage over
scheme-routed backends (`memory`, `file`, `container`, `bundle`, `http`/`https`) behind
one interface, with a JSON format layer on top. Three stacked layers — the Zig library,
a C-FFI, and a Swift wrapper restoring the SPM's `async` API.

Targets macOS (Apple Silicon), Linux and Windows; the Swift wrapper and `bundle://` are
macOS-only. Swift 6.x for the wrapper.

- **`../swiftstorage` is the behavioural spec.** Read its `CLAUDE.md` and the relevant
  `Sources/InferiseStorage/*.swift` before changing semantics — error mapping and edge
  cases come from there. Never modify it.
- **The Swift wrapper, not the Zig API, restores the Swift-facing shape.** Never contort
  the Zig layer to suit the boundary.

## Build / Test

Always drive builds through the Makefile — never raw `zig build` or `swift build`.

```sh
make validate              # the gate: clean, format, lint, build, test, both toolchains
make test                  # zig build test, then swift test
make test-zig              # Zig tests only
make linux / make windows  # cross-compile checks
make cli                   # build and run the command-line walkthrough
make web                   # build and serve the web demo (WEB_PORT=9000 to pin the port)
make docs                  # generated docs on DOCS_PORT (8080 by default)
```

- Run `make validate` before considering a change done.
- **`make linux` and `make windows` are not in `validate`.** Run them by hand at every
  milestone; they are the only Linux/Windows coverage there is.
- **Neither demo is in `validate`**, and `zig build` alone compiles neither `cli/` nor
  `web/`. Run them by hand after touching either directory — `make cli` / `make web`
  build and run; there is no build-only Make target (`make linux` / `make windows`
  compile them through the `cli-exe` / `web-exe` steps). Their *tests* run in
  `make test-zig`, but a test is not a compile of the executable.
- **`swift build` alone does not work, by design.** The Swift package finds the static
  library through a pkg-config file `zig build` writes into `zig-out/lib/pkgconfig`, and
  the Makefile is what sets `PKG_CONFIG_PATH`. Nothing installs outside the build tree.
- **`make test-zig` starts a Python HTTP fixture** (`scripts/http_fixture.py`) for the
  `http://` tests and publishes its port through `ZIGSTORAGE_HTTP_FIXTURE_PORT`. Raw
  `zig build test` finds it unset and fails rather than skipping the request path.
- `zlint` and the Swift tools are invoked by absolute path under `/usr/local/inferise/`.
- **`build.zig.zon`'s `.version` is the single source of truth**, read by `build.zig`, the
  FFI and `make tag`, so nothing can drift.
- **The static library is installed with plain `b.installArtifact`.** Zig 0.17
  8-byte-aligns archive members, so Apple's linker takes the archive as built; the
  `zigbuildx.Archive` re-lay that 0.16 needed is gone.
- **The pkg-config file locates the library through `${pcfiledir}`.** The install prefix
  exists only once a step runs, so `build.zig` cannot write it; the include directory is
  the absolute source root, resolved when `build.zig` runs.
- **`zigbuildx` is the one Zig package dependency, and it is build-only** — imported from
  `build.zig` and nowhere else, pinned by `.url` + `.hash`, never `.path`. Moving it to a
  newer version is `zig fetch --save` and nothing else.

## Module layout

```
src/          the Zig library — one primary type per file, imports via module.zig
cli/          command-line walkthrough (make cli)
web/          web demo: a server whose every route is one call into Node or JsonFormat
include/      hand-written C header, module map, pkg-config template
Sources/      the Swift wrapper over the FFI
Tests/        Swift tests and the committed fixture bundle
scripts/      the Python HTTP test fixture
styleguide/   separately cloned, gitignored — never edit or commit
zig-out/      generated
```

- `src/node.zig` is the entry point to everything; `src/ffi.zig` is the C surface.
- `src/conformance.zig` is the executable specification — test-only, and exported from
  the barrel only because that is a sibling test's sole route to it. `src/scratch.zig`
  (`Scratch`, a temporary directory by its real path) is test-only on the same terms;
  a test that touches disk uses it rather than its own `realPathFileAlloc` + `join`.
- **`src/root.zig` exists only so `zig build docs` has a root.** Autodoc roots a module
  at `root.zig`; ZIGSTYLE requires the barrel to be `module.zig`, which can never match.
  Nothing imports it. **Do not delete it as dead code.**

## Architecture conventions

### Node and addressing

- **`Node` is the whole API.** Every operation is a method on it and names no storage
  (`node.read(.all)`). Nothing above it dispatches by scheme by hand. It owns the backend
  its scheme names, built at `init`, but not the assets — every scheme's state outlives
  the node, so two nodes at one address always see the same asset, including across FFI.
- **Dispatch is a closed tagged union**, not a vtable: adding a scheme cannot compile
  until every dispatch site handles it. Operations take a *pointer* to the backend, never
  a copy — a backend holds live session state, and a copy loses writes silently.
- **Replacing an asset is a session**: `open` stages an empty replacement,
  `write`/`append` build it, `save` commits by flushing *then* renaming (no opt-out on
  that order), `close` ends it without committing. There is no `create`. Outside a session
  the same mutators edit in place and `save` is a durability barrier.
- **Three directory operations go beyond the SPM**, asked for by the harnesses so that no
  consumer needs `std.Io.Dir`: `createDirectory(mode)` builds the directory and its parents and
  sets `mode` on the leaf *after* creation, so the umask cannot narrow it;
  `setPermissions(mode)` is `NotFound` on nothing and a no-op on Windows; `list` is one
  level, directories included with a trailing slash, collected into a snapshot. `list`
  builds every child from the node's *own* URL — so `container://` and a rooted `file://`
  stay in scheme and beneath the root, unlike `enumerate`, which yields real `file://`
  paths. `memory://` stores nothing for a directory: `createDirectory` only checks no
  asset is in the chain, the mode is accepted and ignored, and `list` is `NotFound` until
  something is stored beneath. `bundle://` and `http://` report `Unsupported`. In C,
  `list` opens with `inferise_storage_list_open` and reads back through the
  `enumerate_next`/`enumerate_close` pair; `create_directory` spells its optional mode
  as `mode` plus `has_mode`.
- **Paths, raw files and links go beyond the SPM too (1.8.0), for the same consumers.**
  `Node.initPath` addresses a filesystem path (no cwd read for an absolute one; each
  segment escaped by `NodeUrl.writeFileUrl`/`writePathUrl`). `Node.openFile(.{ .mode =
  .read | .write | .append, .create, .truncate })` hands out a `std.Io.File` the caller
  closes — in place, outside sessions, so `write`/`append` are `Busy` while the node has a
  session open; `append` is end-at-open, not `O_APPEND` (`std.Io` has none). `Node.resolve`
  follows every link and returns a node in the same scheme and confinement; a
  `container://` link leading out is `InvalidUrl`. Both are `file://`/`container://` only;
  the other schemes report `Unsupported` (`Conformance.runFileUnsupported`). In C they are
  `inferise_storage_node_create_path`, `inferise_storage_open_file` (synchronous;
  `inferise_storage_file` is an `int` on POSIX and a `HANDLE` on Windows) and
  `inferise_storage_resolve` (the address as text, like `move`); in Swift
  `StorageNode(path:)`, `openFile(mode:create:truncate:)` → `FileHandle`, and `resolved()`.
- **`removeTree` is the recursive removal; `remove` stays asset-only.** `NotFound` when
  absent, `NotADirectory` on an asset — or on a symlink, since the leaf is examined
  without following links — and `InvalidUrl` on an empty path, which names a root (the
  filesystem, a home, a container, the whole `memory://` store). On disk it is
  `Dir.deleteTree`, which opens subdirectories with `follow_symlinks = false` and
  unlinks a link inside the tree rather than descending it; not atomic, not durable.
  `container://` refuses its own root before resolving, since the resolved path is
  indistinguishable from any other. `memory://` drops every key under the prefix in one
  lock hold (exact key wins → `NotADirectory`). `bundle://`/`http://` are `Unsupported`.
- **`moveTo` follows `mv`** — an existing directory takes the asset inside it, anything
  else is a rename onto the destination — so it answers with a *new* node at wherever the
  asset landed, and the source node is finished. Same scheme only.
- **The address is frozen at `init` and is the identity.** No setter: it also selects the
  backend, and `eql`/`hash` would start disagreeing with themselves.
- **An address is canonicalised at `init`.** Escapes decode in and re-encode out by one
  rule, so `a b.json` and `a%20b.json` are one node. `node.url` is the canonical spelling
  and the thing to store; `absoluteString()` is display-only. Scheme and host are never
  absent — no routable scheme means `file://`, empty authority `localhost` — so
  `s3://bucket/key` resolves as a file address rather than erroring.
- **Ports and queries are carried; userinfo and fragments are refused**, as are a port or
  query on a *local* scheme, which would alias two addresses onto one file. A query is
  never decoded: folding `%26` into `&` re-spells one parameter as two, and only the
  server can read it.
- Allocation comes from `self.allocator`; results are freed with the allocator the node
  was built with. `Environ` is an explicit capability on `Node.init` because `std.Io`
  exposes none — and 0.17 leaves no alternative, `getenv` and friends being gone.

### The five backends

`Scheme` is closed and every scheme has one backend, but not every backend has one
scheme: `http` and `https` are two tags over one type, because the tag is what the
canonical address is rebuilt from.

- **`memory://`** — a hash map under a reader-writer lock, shared process-wide.
  Directories are implicit prefixes, so an empty one cannot exist — `createDirectory`
  stores nothing — and the store never evicts.
  Map, lock and allocator are container-level statics; the *session* is a field, belonging
  to the node that opened it. **The store's allocator is not the node's**: `self.allocator`
  for results the caller frees, `store_allocator` for what the map keeps — getting it wrong
  is a cross-allocator free. `MemoryBackend.reset` is for tests and destroys live nodes.
- **`file://`** — the real filesystem, positional reads, sessions staged in a sibling temp
  file that is randomly named and created `.exclusive` (a predictable sibling can be
  pre-created as a symlink and written through). **A `~` *authority* names the home
  directory**, resolved from the node's `Environ`: `file://~/notes.txt` is the home,
  `file:///~/notes.txt` is the absolute path `/~/notes.txt`. A schemeless text beginning
  `~` is spelled into the first form when the address is built — that split is the whole
  feature, because `NodeUrl` strips the leading separator and the two would otherwise
  canonicalise identically. Only the leading tilde, alone or before a separator.
  **Confinement is opt-in**: `initRooted`, or `setRoot` later, resolves every address
  beneath that root. A rooted backend refuses a `~` outright, on the same terms as `..`.
- **`container://`** — resolves this application's container and forwards to the file
  backend. Never spelled in the URL: per-user data directory (`~/Library/Application
  Support`, `$XDG_DATA_HOME`, `%APPDATA%`) plus the application identifier. Sandboxing
  needs no branch — such a process is handed a `HOME` already inside its container. An
  override replaces the directory outright, identifier included.
- **`bundle://`** — read-only through CoreFoundation `CFBundle`, so search semantics are
  real. Every mutation is `Unsupported`; a nested address falls back to a flat lookup.
- **`http://`/`https://`** — an object store, not a filesystem: whole-object `PUT`,
  `Content-Range` partial writes where supported, no listing, so `enumerate` is
  `Unsupported` and a non-zero `truncate` has no verb. The session *is* the atomicity
  story — the body is staged in memory and sent as one `PUT`, so an asset larger than
  memory cannot be written. Client is process-wide. Reads follow up to three redirects,
  mutations never do (a request with a body is not repeatable), and a trailing slash is
  an ordinary address here unlike the other four. **Only a whole-body `GET` accepts a
  compressed transfer** (`gzip`/`deflate`, decoded on arrival, so the caller gets the
  asset's bytes); a ranged read, `HEAD` and every mutation send `identity`, because a
  range or a size is of the asset's bytes, and a compressed body's `Content-Length` is
  the encoding's. Requests are **unbounded** unless `timeout_ms` is set, and the bound
  covers the whole exchange. Status mapping is the backend's boundary:
  `404`/`410`→`NotFound`, `401`/`403`→`Permission`,
  `409`/`412`→`AlreadyExists`, `408`/`429`/`502`/`503`/`504`→`Transient`,
  `501`→`Unsupported`, `416` on a ranged read → empty, everything else `Permanent`.

**Joining onto a root confines nothing — `FileBackend.isConfined` is the rule that does.**
A path is not normalised on the way in: `..` survives canonicalisation and `%2e%2e`
decodes into one. Every rooted scheme runs the check before it joins, and an address that
would escape is `InvalidUrl`. This closed a real hole — `container:///../../etc/passwd`
under a container of `/tmp/pinned` resolved to `/etc/passwd`.

### Concurrency

The core is async and thread-safe. Any function taking `io: std.Io` is async; the caller
chooses concurrency via `io.async`/`io.concurrent`.

- Use **`std.Io.RwLock`, never `std.Thread.RwLock`** — the thread lock hardcodes OS-thread
  parking and is not cancellable, fixing the library as blocking whatever `Io` a host
  installs.
- **Never hold a lock across an `Io` operation**, with the one exception below. The clock
  counts: `std.Io.Clock.real.now` dispatches through the vtable, which is why
  `MemoryBackend` reads the timestamp *before* taking the lock and passes it in.
- **The exception is a session**, whose state is shared by every call against that node —
  overlapping appends would race the length, and a `close` could shut a descriptor another
  is writing. Both backends hold their lock across the whole session branch. Serialising
  is the semantics, not a workaround.
- The guarantee is **memory safety, not ordering**. Which of two overlapping appends lands
  first is undefined, as for two `write(2)`s to one descriptor.
- **A waiter is not free**: on `std.Io.Threaded`, which the FFI installs, `std.Io.RwLock`
  parks a pool thread. `memory://`'s lock is on the store, so its operations serialise
  process-wide.
- Overlapping session calls **block** rather than returning busy — except `move`, which
  reports `Busy`, because a session commits by renaming onto the very path being moved and
  waiting would give a wrong result rather than a slow correct one.

### The C boundary

- A node handle and callback context must stay valid until the callback runs. **Byte
  buffers need only survive the submitting call** — the library copies them.
- **Releasing a handle never depends on the library being initialised**, and neither the
  allocator nor the `Io` may be torn down: freeing a node reaches through the `Io` it
  captured at `init`. `Runtime.allocator`, `Runtime.io` and `Runtime.threaded` are
  process-wide and take no receiver.
- **The runtime is taken by a call, not merely read.** `acquireRuntime`/`releaseRuntime`
  bracket every entry point; `inferise_storage_deinit` clears the pointer then drains.
- **The FFI hands nodes the real process environment through a hand-declared libc block**
  (`Runtime.processEnviron`): `_NSGetEnviron` on Darwin, `environ` elsewhere, nothing on
  Windows. 0.17 produces an `Environ` only from `std.process.Init`, which a library never
  sees. **This makes libc a dependency on every POSIX target**, linked in `build.zig`.
- Per-call `Options` are written onto **the node's own backend** by `applyOverrides`, safe
  only because a node owns its backend. Values are copied, since a session spans calls.
  `timeout_ms` applies unconditionally — zero is a real value meaning "no bound".
- **`inferise_storage_move` is the only entry point taking two handles**; both must stay
  valid until completion, one `Options` governs both, and the landing address comes back
  as text in `Result.bytes`.
- **Identity and address components cross the boundary; Swift rebuilds none of them** —
  comparing a Foundation `URL` would drift from the core the moment canonicalisation
  changed. Each accessor returns a pointer borrowed until the node is freed.
- **Every Zig capability is exported**, even where C cannot express its shape: the format
  layer crosses as JSON documents rather than typed values, best-effort as in Zig. The
  wrapper is a passthrough or it is a second implementation; there is no third option.
  **Two exceptions: `NodeReader`** (`Node.reader`) **and `NodeWriter`** (`Node.writer`),
  which add no operation, only a Zig shape — their C and Swift equivalents are the ranged
  read and the session already exported. **`Progress` (`Node.progress`) is not yet
  exported** (see "Not yet implemented"); it is meant to be, not an exception.
- `include/inferise_storage.h` is hand-written and kept honest by `src/header_test.zig`,
  which `@cImport`s it and compares enums, sizes, alignments and offsets. **Update both
  together.**
- `src/module.zig` has a `comptime { _ = ffi; }` block. **Do not remove it** — without it
  the exports are never analysed and the shipped library has no symbols.

### Streaming and the format layer

- `streamTo` is exported and Swift's `stream()` uses it, so a streamed read holds the
  backend's lock or file handle for the whole transfer and can never straddle a commit.
  **Do not reintroduce chunking built from repeated ranged reads** — a rename between two
  of them splices old contents onto new. `NodeReader` *is* repeated ranged reads, kept for
  consumers that must pull (a decompressor, one entry of an archive); it says so, and
  `stream()` must never be built on it.
- **That isolation is against a commit, not against every writer.** On disk the transfer
  holds one descriptor, but `write`/`append`/`truncate` from another node reach the same
  inode and can land partway through.
- `streamFrom` drains a `std.Io.Reader` into a session a page at a time, **composed from
  `open`/`append`/`save` rather than dispatched to a backend** — a backend-level version
  would hold `memory://`'s process-wide lock for the whole transfer. Writing across C is
  the session in full, and **the three calls must be chained**, each submitted from the
  previous completion, since submissions run concurrently.
- **`NodeWriter` is the push half `streamFrom` is not**: a session behind `std.Io.Writer`
  (`init` opens, each drain `append`s, `finish` saves, `deinit` without `finish` closes),
  so one node streams into another as `source.streamTo(&into.interface, .all)` — one
  `GET` for `http://`, never ranged reads. Atomic as every session is: a failed download
  into a file leaves the file as it was.
- **`Progress` counts a transfer for a watcher that polls**: two atomics, `transferred`
  and `expected` (zero when no length was announced), owned by the caller and set on
  `Node.progress`. Only `http://`/`https://` report, on each read that brings a body
  back; `transact` zeroes them before sending, so a failure never shows the previous
  transfer's counts, sets `expected` once the response head arrives (after redirects) and
  counts through `std.Io.Reader.Hashed` *beneath* the decompressor, so a compressed body
  is counted as it travelled and reaches its `Content-Length` exactly.
- `JsonFormat` offers whole-file `load`/`save` and partial-key `getKey`/`setKey`, each
  with a `*Data` variant taking JSON rather than a typed value — that is what C exports.
  Several stores share one file, each owning one top-level key; output is byte-stable with
  sorted keys. **It sits on top of the byte layer and must never become a backend.**
- **Best-effort throughout** — a missing, corrupt or undecodable asset resolves to null —
  **except that `setKey` refuses to write a document it could not read.** It rewrites the
  whole document, so "no document yet" and "could not be read" must stay distinct or a
  permission failure drops every sibling key. Swift's `StorageJSONFormat` is a translator
  over the C entries, not a second implementation.

### Documentation and style

Follow `styleguide/ZIGSTYLE.md`; read `ZIGMIGRATE.md` before using any `std` API not
verified against 0.17.0, and never leave a deprecation warning behind. Swift follows
`SWIFTSTYLE.md`; SwiftLint runs `--strict` with zero violations and its rules are never
disabled — fix the code.

- Every function carries a `///` doc stating **what it does, not how**, and documents
  every parameter; a type's doc is where its design rationale goes. Mechanism belongs in
  a `//` comment beside the code.
- **A URL path and a filesystem path take different splitters.** `node.path()` always
  uses `/`, so split it with `std.Io.Dir.path.basenamePosix`; a path from `absolutePath` takes
  the platform-aware `dirname`. Both appear within a few lines of each other in
  `FileBackend.move`.

## Project-state heads-ups

- **`created` is null for `file://`.** The platform stat carries no creation time.
- **A Windows commit is not atomic**, and neither is a move onto an existing destination:
  the destination must be unlinked first, leaving a window.
- **A move does not always change `file://`'s etag.** It is `"{size}-{modified}"` with
  `modified` in whole **seconds**, so a rename changing neither leaves it identical —
  which is most moves, though the mtime touch is applied regardless. Sub-second precision
  would fix it and change every etag on that backend, so it is deliberately not done.
- **On Darwin, syncing is `fsync(2)`, not `F_FULLFSYNC`** — survives a crash, not power
  loss. `std.Io` exposes no `fcntl`.
- **CoreFoundation and libc bindings are hand-declared.** Nothing cross-checks the
  signatures at compile time, so a wrong one is a runtime crash rather than a build
  failure. Keep the declared set minimal; release every `Create`/`Copy` result once.
- **`move`'s cross-device fallback cannot be reached from a unit test** — it needs a second
  mounted filesystem. A targeted test calls `copyAcrossDevices` directly, so only the
  `EXDEV` routing into it is unasserted.
- **`web/`'s `Request.head` slices die when the body is read.** `readerExpectContinue`
  reuses the buffer, so a route's key and content type must be copied before draining.
  Getting this wrong produced a garbage key surfacing as `OutOfMemory`, not a crash.
- **`zlint` only lints files tracked in a git repo** — outside one it reports "0 files"
  and exits 0, a silent pass. Three conflicts are resolved in-tree: `unused-decls` rejects
  the scoped logger where a file never logs (omitted) and the `std` import in
  `src/backend.zig` (which opens on `module.zig`), and `case-convention` rejects the C
  ABI's snake_case exports (`src/ffi.zig` disables it file-wide).
- **`_ = self;` on a backend operation is required, not a leftover.** The eighteen
  operations dispatch with `inline else`, so every variant's method takes the same shape
  whether or not it reads the instance. Do not "fix" them.
- **One deliberate ZIGSTYLE deviation**: `init`/`deinit` emit no `@src()` entry trace.
  Diagnostics stay on the failure path.
- **Never build a `file://` address by formatting a path into it** (`"file://{s}"`). A
  space or `%` in the name then names a different file or fails as a malformed escape;
  every consumer once had such a copy, and `container://`/`bundle://` resolved their
  `file://` carrier that way until 1.8.0. Address a path with `Node.initPath`, or write
  one with `NodeUrl.writeFileUrl`.
- **The sibling repos depend on the 1.8.0 operations.** zigacp2, the six harnesses
  (`zigclaude`, `zigcodex`, `ziggrok`, `ziggemini`, `zigcopilot`, `zigafm`) and zigagent
  address every path through `initPath`; zigcopilot, zigcodex, ziggrok and ziggemini
  decompress through `Node.reader`; ziggrok, ziggemini and zigcopilot hand their child's
  stderr a `Node.openFile` handle; ziggrok and ziggemini find their CLI through
  `Node.resolve`. A change to any of them is a change to those repos: build them
  (`zigagent`'s `make validate` builds every harness).

## Not yet implemented

- **`Progress` across C and Swift.** Zig-only so far: the plan is a pointer to two
  `uint64_t` counters in `inferise_storage_options`, applied by `applyOverrides` like
  `timeout_ms`, and Foundation's `Progress` on the Swift side. Header, `header_test.zig`
  and the wrapper move together.
- **A body-size cap for `http://`.** A read has no size limit, so a hostile server can
  exhaust memory with an endless chunked body — and since a whole-body `GET` accepts
  `gzip`/`deflate`, at roughly 1000:1 amplification (about 1 MB sent for 1 GB
  allocated). The plan is `HttpBackend.max_body_bytes` beside `timeout_ms`: zero means
  no cap and is the default, it is checked in `transact` on the *decoded* bytes (so it
  bounds expansion and plain bodies alike), exceeding it is `Permanent`, and it crosses
  C through `Options` like `timeout_ms`. Header, `header_test.zig` and the wrapper move
  together — worth landing alongside the `Progress` export. Refusing compression
  instead would cost bandwidth everywhere and still leave plain bodies unbounded.
- **A cross-device *directory* move** reports `Unsupported`. `removeTree` now exists, but
  the copy-then-remove fallback for a directory has not been built on it.
- **Proxies.** `std.http.Client` would honour `http_proxy`/`https_proxy` nearly free, but
  nothing hands `HttpBackend` an environment — the network backends take only an
  allocator. Supporting them means threading the environment into the client. Until then,
  **on a network requiring a proxy every `http://` operation fails at connect**, mapping to
  `Transient` and inviting a retry that cannot succeed.
- Compare-and-swap, an S3 backend, and every serialization
  format except JSON — deferred in the Swift package and deferred here.
- **Nothing is installed or distributed.** No committed `.a`, no `.binaryTarget`; every
  artifact stays under the build directory. Revisit when an external consumer exists.
