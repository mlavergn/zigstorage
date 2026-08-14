# Zig Storage

> Byte storage over scheme-routed backends, with a JSON format layer, vending a C-FFI and a drop-in Swift API.

## Overview

Zig Storage is a Zig 0.16.0 port of the Swift `InferiseStorage` SPM. **A `Node` is the whole API**: a URL you operate on directly. Every operation is a method on it, the scheme in the URL selects the backend, and a caller never dispatches by hand. Four backends sit behind that one interface — an in-memory store, the real filesystem, the local application container, and read-only bundled resources — with a typed-object format layer on top of the bytes.

It suits application settings and cached assets: address a resource once and the same code works over any backend. The Zig core is async and cancelable, and a Swift wrapper restores the SPM's `async` API so existing callers need no changes.

## Requirements

- Zig 0.16.0 (`/usr/local/inferise/zig`)
- Swift 6.x, plus SwiftFormat and SwiftLint — for the wrapper only
- `zlint` for Zig linting
- Target platforms: macOS (Apple Silicon), Linux, Windows. The Swift wrapper and `bundle://` are macOS-only
- `styleguide/` is a separately cloned repo and is gitignored; clone it before building

## Setup

```sh
git clone git@github.com:inferise/zigstorage.git
cd zigstorage
make build
```

`make build` builds the Zig library, then Swift against it. **`swift build` on its own does not work, by design** — the Swift package finds the static library through a pkg-config descriptor that only the Makefile points at. Always go through `make`.

```sh
make validate    # clean, format, lint, build, test — both toolchains
make test        # zig build test, then swift test
make linux       # cross-compile check
make windows     # cross-compile check
make run-demo    # build and run the walkthrough
```

Nothing is installed and no binaries are distributed; every artifact stays under the build directory.

## Configuration

The library reads no configuration files and no environment variables of its own — everything arrives as an argument.

- **`environ`** — handed to `Node.init` as a capability, because `std.Io` exposes no environment access. `container://` resolves its directory through it, from `HOME`, `XDG_DATA_HOME`, or `APPDATA`. Pass `.{ .block = .empty }` when no container addresses are used.
- **Per-call overrides** — `container://`'s directory and `bundle://`'s bundle are overridable per instance: `StorageContainerService(applicationSupport:)` and `StorageBundleService(bundle:)` in Swift, `container_root` and `bundle_path` on the C `Options` struct. A container override replaces the whole directory, application identifier included.
- **Diagnostics** — `inferise_storage_set_log_level` and `inferise_storage_set_log_callback` redirect the scoped logger, which otherwise writes to stderr.
- **`DOCS_PORT`** — the port `make docs` serves on, 8080 by default.

No secrets are involved: the library stores bytes a caller supplies and holds no credentials of its own.

## Usage

Zig — a node is the whole API. Nothing else is constructed:

```zig
var node = try mod.Node.init(allocator, io, environ, "file:///tmp/settings.json");
defer node.deinit();

try node.open();          // stage a replacement
try node.append("{}");    // build it
try node.save();          // commit, atomically

const bytes = try node.read(.all);
defer allocator.free(bytes);
```

Swift — the same shape, exactly as in the SPM:

```swift
let node: StorageNode = try StorageNode(url)
try await node.replace(data: Data("{}".utf8))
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

Three stacked layers, each consuming the one below it:

| Layer | What it is |
| --- | --- |
| `src/` | The Zig library — async, cancelable, `std.Io`-driven. macOS, Linux, Windows. |
| `include/` | A hand-written C-FFI header and module map — opaque handles, `int` error codes. |
| `Sources/InferiseStorage/` | A Swift wrapper over the FFI restoring `async` / `AsyncThrowingStream`. macOS only. |

`Node` is the central type. It owns the backend its scheme selects, and every operation is one of its methods — `read`, `streamTo`, `open`, `close`, `isOpen`, `write`, `append`, `truncate`, `save`, `enumerate`, `fetchAttributes`, `remove`, `exists`, `isEmpty`. Replacing an asset is a session: `open` stages an empty replacement, `write` and `append` build it, and `save` commits it atomically. The same mutators outside a session edit what is already there, in place. `JsonFormat` sits on top of the byte layer and works unchanged over every backend.

An address is canonicalised at construction: escapes are decoded and re-encoded by one rule, so `a b.json` and `a%20b.json` are one node. `url` is the canonical escaped spelling — the one to store or pass on — and `absoluteString()` is the decoded one, for display. A text naming no routable scheme addresses a local file, and an empty authority is `localhost`, so scheme and host are never absent and construction fails only on a malformed escape.

`src/conformance.zig` is the executable specification — generic over the backend and run against all four, so a behavioural change has to hold everywhere or the build fails.

Design rationale, backend semantics, platform caveats, and the internal rules are in [CLAUDE.md](CLAUDE.md).
