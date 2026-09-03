# Zig Storage

> Byte storage over scheme-routed backends, with a JSON format layer, vending a C-FFI and a drop-in Swift API.

## Overview

Zig Storage is a Zig 0.16.0 port of the Swift `InferiseStorage` SPM. **A `Node` is the whole API**: a URL you operate on directly. Every operation is a method on it, the scheme in the URL selects the backend, and a caller never dispatches by hand. Five backends sit behind that one interface — an in-memory store, the real filesystem, the local application container, read-only bundled resources, and remote endpoints over HTTP — with a typed-object format layer on top of the bytes.

It suits application settings and cached assets: address a resource once and the same code works over any backend. The Zig core is async and cancelable, and a Swift wrapper restores the SPM's `async` API so existing callers need no changes.

## Requirements

- Zig 0.16.0 (`/usr/local/inferise/zig`)
- Swift 6.x, plus SwiftFormat and SwiftLint — for the wrapper only
- `zlint` for Zig linting
- Target platforms: macOS (Apple Silicon), Linux, Windows. The Swift wrapper and `bundle://` are macOS-only
- `make test` needs `python3` on PATH: the `http://` tests talk to a small fixture under `scripts/`, started and stopped by the Makefile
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
make demo        # serve the web demo on a random loopback port
make run-demo    # build and run the command-line walkthrough
```

`make demo` starts a small web server that exercises the library by hand: create,
read, update, delete and list byte assets, plus a JSON store where each top-level
key belongs to a different caller. It stores everything in `memory://`, so a run
leaves nothing on disk. It binds a random port in the user range so several can run
side by side, prints the address, and opens a browser at it — pin the port with
`make demo WEB_PORT=9000`, and set `ZIGSTORAGE_WEB_OPEN=0` if you would rather it
did not open a browser for you.

It can also reach the real filesystem, to exercise `file://`. That is **off until
you turn it on**, and the switch is enforced by the server rather than by the page:
reads and listing then cover the directory the demo was launched from, while writes
and deletes stay inside a `zigstorage-demo/` subdirectory of it. The server binds
loopback only and has no authentication, so treat the gate as a guard against
accident rather than against anything hostile that can already reach the port.

Nothing is installed and no binaries are distributed; every artifact stays under the build directory.

## Configuration

The library reads no configuration files and no environment variables of its own — everything arrives as an argument. The demos are not the library: the web demo reads `ZIGSTORAGE_WEB_PORT`, and the walkthrough reads `TMPDIR`.

- **`environ`** — handed to `Node.init` as a capability, because `std.Io` exposes no environment access. `container://` resolves its directory through it, from `HOME`, `XDG_DATA_HOME`, or `APPDATA`. Pass `.{ .block = .empty }` when no container addresses are used.
- **Per-call overrides** — `container://`'s directory and `bundle://`'s bundle are overridable per instance: `StorageContainerService(applicationSupport:)` and `StorageBundleService(bundle:)` in Swift, `container_root` and `bundle_path` on the C `Options` struct. A container override replaces the whole directory, application identifier included.
- **`file://` home addresses** — `~/notes.txt` resolves against the home directory the process was given. The marker is the **authority**, so that address is spelled `file://~/notes.txt`, and `~` alone names the home itself. `file:///~/notes.txt` is a different address — the absolute path `/~/notes.txt`, a directory that happens to be called `~` — which is what keeps a real one reachable. Only the leading tilde counts, `docs/~/x` is an ordinary directory, and the tilde survives into `node.url` so a stored address stays portable rather than naming one machine's home. A *rooted* backend refuses a home address outright, since expanding one would resolve outside the subtree the root exists to confine. The address keeps its `~`, so it stays portable between machines and users, and only the path behind it names one home. Only a leading tilde counts — `docs/~/x` is an ordinary directory that happens to be named one — and a *rooted* backend refuses a home address outright, since expanding one would resolve outside the subtree the root exists to confine. Resolution needs the `environ` you pass to `Node.init`; an environment naming no home reports `InvalidUrl` rather than guessing.
- **`file://` confinement** — a file backend addresses the whole filesystem by default, and one built with `FileBackend.initRooted` (or narrowed later with `setRoot`) resolves every address beneath that root and refuses anything that would climb out of it. Opt in when the path comes from somewhere you do not control; leave it off when your own code names the paths.
- **Request timeout** — `http://` and `https://` requests are unbounded unless a caller asks otherwise: `StorageHttpService(timeout:)` in Swift, `timeout_ms` on the C `Options` struct, `HttpBackend.timeout_ms` in Zig. Zero means no bound and is the default, so a server that accepts a connection and then stalls will block indefinitely until you say otherwise. The bound is per request, not per session.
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
cli/         the Zig command-line walkthrough
web/         the web demo — a server exercising the library over HTTP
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

`Node` is the central type. It owns the backend its scheme selects, and every operation is one of its methods — `read`, `streamTo`, `open`, `close`, `isOpen`, `write`, `append`, `truncate`, `save`, `enumerate`, `fetchAttributes`, `remove`, `moveTo`, `exists`, `isEmpty`. `moveTo` follows `mv`: a destination that already exists as a directory takes the asset inside it, anything else is a rename onto it, and because the asset can land somewhere neither address names, it answers with a node at the address it reached. Replacing an asset is a session: `open` stages an empty replacement, `write` and `append` build it, and `save` commits it atomically. The same mutators outside a session edit what is already there, in place. `JsonFormat` sits on top of the byte layer and works unchanged over every backend.

An address is canonicalised at construction: escapes are decoded and re-encoded by one rule, so `a b.json` and `a%20b.json` are one node. `url` is the canonical escaped spelling — the one to store or pass on — and `absoluteString()` is the decoded one, for display. A text naming no routable scheme addresses a local file, and an empty authority is `localhost`, so scheme and host are never absent and construction fails only on a malformed escape.

`src/conformance.zig` is the executable specification — generic over the backend and run against all four local ones, so a behavioural change has to hold everywhere or the build fails. `http://` is not enrolled: a remote endpoint cannot satisfy it, so it has focused tests instead.

Design rationale, backend semantics, platform caveats, and the internal rules are in [CLAUDE.md](CLAUDE.md).
