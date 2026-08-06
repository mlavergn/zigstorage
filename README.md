# Zig Storage

> Byte storage over scheme-routed backends, with a JSON format layer, vending a C-FFI and a drop-in Swift API.

## Overview

Zig Storage is a Zig 0.16.0 port of the Swift `InferiseStorage` SPM. A caller addresses a resource by URL and operates on it; the scheme selects the backend. Four backends sit behind one interface — an in-memory store, the real filesystem, the local application container, and read-only bundled resources — and a typed-object format layer sits on top of the bytes.

The package ships three stacked layers:

| Layer | What it is |
| --- | --- |
| `src/` | The Zig library — async, cancelable, `std.Io`-driven. macOS, Linux, Windows. |
| `include/` | A hand-written C-FFI header and module map — opaque handles, `int` error codes. |
| `Sources/InferiseStorage/` | A Swift wrapper over the FFI restoring `async` / `AsyncThrowingStream`. macOS only. |

The Zig layer is a Zig-idiomatic redesign rather than a transliteration. The Swift wrapper — not the Zig API — is what makes the package a drop-in replacement for the SPM, so neither layer is contorted for the other.

**Nothing in the Zig layer is a blocking contract.** Every operation takes `std.Io` and is written in direct style, which under Zig 0.16 means async without function colouring: the caller chooses concurrency with `io.async` / `io.concurrent` and awaits a `Future`, and every operation is cancelable. Synchronisation uses `std.Io.RwLock`, never a thread-blocking lock, and no lock is held across an `Io` operation.

For callers that cannot await — a C host, or any completion-driven runtime — `AsyncStorage` presents the same operations as a callback API. It is an adapter over the same implementation, not a second one.

## Requirements

- Zig 0.16.0 (`/usr/local/inferise/zig`)
- Swift 6.x, plus SwiftFormat and SwiftLint, for the wrapper only
- `zlint` for Zig linting
- Target platforms: macOS (Apple Silicon), Linux, Windows. The Swift wrapper and `bundle://` are macOS-only

The `styleguide/` directory is a separately cloned repo and is gitignored; clone it before building.

## Setup

```sh
git clone git@github.com:inferise/zigstorage.git
cd zigstorage
make build
```

`make build` is the entry point: it builds the Zig library, then Swift against it. **`swift build` on its own does not work, by design** — the Swift package finds the static library through a pkg-config descriptor that `zig build` generates into `zig-out/lib/pkgconfig`, and the Makefile is what points `PKG_CONFIG_PATH` at it. Nothing is installed and no binaries are distributed; every artifact stays under the build directory.

```sh
make validate    # clean, format, lint, build, test — both toolchains
make test        # zig build test, then swift test
make linux       # cross-compile check
make windows     # cross-compile check
make demo        # build the Zig walkthrough
make run-demo    # build and run it
```

Cross-compilation is compile-only: Linux and Windows are built but never executed, so platform mistakes are caught at compile time and behavioural ones are not.

## Usage

Zig — the caller owns a `Storage` and hands it the allocator, `Io`, and environment:

```zig
var storage = mod.Storage.init(allocator, io, environ);
defer storage.deinit();

var node = try storage.url("memory:///settings.json");
defer node.deinit();

try node.create(&storage, "{}", false);
const bytes = try node.read(&storage, .all);
defer allocator.free(bytes);
```

Swift — a node is the whole API, exactly as in the SPM:

```swift
let node: StorageNode = try StorageNode(url)
try await node.create(data: Data("{}".utf8))
let bytes: Data = try await node.read()
```

## Architecture

```
src/         the Zig library — one primary type per file, barrel imports via module.zig
cli/         the Zig demo executable
include/     C-FFI header, module map, pkg-config template
Sources/     the Swift wrapper and its demo
Tests/       Swift tests, and the committed fixture bundle
```

### Byte layer

Four scheme-routed backends, each owning exactly one scheme:

- **`memory://`** — a hash map under a reader-writer lock. Directories are implicit prefixes, so an empty directory cannot exist; the store never evicts.
- **`file://`** — the real filesystem, addressed directly. No configured root and no sandbox: a node can touch anything the process can. Positional reads, and an atomic create by temp-file-and-rename. Every mutation takes `fsync`, which flushes to the medium before the rename commits, so a crash cannot leave a half-written asset. A standalone `sync` flushes an asset without writing to it, so batched unsynced writes cost one device round trip rather than one each.
- **`container://`** — resolves a well-known base directory and forwards to disk. `Application Support` is the **portable token on every platform**, mapping to `~/Library/Application Support`, `$XDG_DATA_HOME`, or `%APPDATA%` — one URL resolves correctly everywhere, which is the reason this scheme exists instead of `file://`.
- **`bundle://`** — read-only, resolved through CoreFoundation `CFBundle`, so bundle search semantics are real rather than approximated. Every mutation reports `Unsupported`, because a bundle is immutable at runtime.

Operations: `read`, `streamTo`, `create`, `createFrom`, `write`, `append`, `truncate`, `sync`, `enumerate`, `fetchAttributes`, `remove`, `exists`. They are hosted on `Node`, so the address is the subject: `node.read(&storage, .all)`. `Storage` is passed rather than stored — it owns the backends and routes by scheme, but a `Node` holding a back-pointer would be tied to one `Storage`'s lifetime instead of staying a pure address. Dispatch is a closed tagged union, so adding a backend cannot compile until every dispatch site handles it.

### Format layer

`JsonFormat` sits **on top of** the byte layer, so the same JSON persistence works over every backend. Its writes are always fsync — configuration is exactly what must not be half-written after a crash, so there is no opt-out. Whole-file `load`/`save` plus partial-key `loadKey`/`updateKey`, where several stores share one file and each owns one top-level key. Best-effort throughout: a missing, corrupt, or undecodable asset resolves to null rather than an error. Output is byte-stable and diffable — keys are sorted, so re-saving unchanged values reproduces identical bytes.

### The conformance suite is the specification

`src/conformance.zig` is generic over the backend type and instantiated once per backend. A behavioural change has to hold on all four or the build fails. The Swift tests deliberately do **not** duplicate it — they cover the boundary's own concerns: error mapping across the `int` codes, stream shape and cancellation, and buffer ownership across the FFI.

### Deliberately not built

`move`, compare-and-swap, explicit directory operations, an S3 backend, and every serialization format except JSON. These are deferred in the Swift package and stay deferred here.

## Notes

- **`sync` on `memory://` and `bundle://` is a no-op that succeeds.** Neither can hold a write that has not landed, so the request is trivially satisfied and a caller iterating mixed schemes never special-cases them.
- **`create` always replaces.** There is no non-replacing mode and no `AlreadyExists` guard: a caller that must not clobber an existing asset calls `exists` first. Guarding it inside `create` would have been a race regardless, since another writer can win between the check and the rename.
- **`created` is null for `file://`.** The platform stat the core uses carries no creation time; `modified` is fully populated. A documented divergence from the Swift package.
- **Windows `create` is not atomic.** POSIX `rename` replaces atomically; Windows needs the destination unlinked first, leaving a window.
- **`fsync` syncs the file, not its parent directory.** A crash right after the rename can leave the destination holding its *previous* contents — a lost update, never a torn asset. Closing that window needs a directory `fsync`, which `std.Io.Dir` does not expose. `remove` takes no `fsync` for the same reason.
- **On Darwin, `fsync` is `fsync(2)`, not `F_FULLFSYNC`.** The bytes reach the device but not through its own write cache, so the guarantee is "survives a crash", not "survives power loss". `std.Io` exposes no `fcntl`.
- **CoreFoundation bindings are hand-declared.** No standard-library bindings exist, so nothing cross-checks the signatures at compile time.
- **`create(stream:)` drains before writing.** The Zig core streams input for real — the file backend writes the reader straight into its temp file — but that path is not exported over the C-FFI, so the Swift wrapper collects the stream first, exactly as the Swift package does.
- **On Darwin, `make` re-archives the static library.** `zig build` can emit a member that is not 8-byte aligned, which Apple's linker rejects; the `repack` target fixes it. Link through `make`, not against `zig-out` directly.
