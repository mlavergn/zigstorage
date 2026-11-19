# Zig Storage

> Byte storage over scheme-routed backends, with JSON and ZON format layers, vending a C-FFI and a drop-in Swift API.

## Overview

Zig Storage is a Zig 0.17.1 port of the Swift `ZigStorage` SPM. **A `Node` is the
whole API**: a URL you operate on directly. Every operation is a method on it, the scheme
in the URL selects the backend, and a caller never dispatches by hand. Five backends sit
behind that one interface — an in-memory store, the real filesystem, the local application
container, read-only bundled resources, and remote endpoints over HTTP — with a
typed-object format layer on top of the bytes.

It suits application settings and cached assets: address a resource once and the same code
works over any backend. The Zig core is async and cancelable, and a Swift wrapper restores
the SPM's `async` API so existing callers need no changes.

## Requirements

- Zig 0.17.1, `zlint`, and — for the wrapper only — Swift 6.x with SwiftFormat and
  SwiftLint. All are found on `PATH`.
- macOS (Apple Silicon), Linux, Windows. The Swift wrapper and `bundle://` are macOS-only.
- `python3` on PATH: the `http://` tests talk to a fixture the Makefile starts and stops.

## Setup

```sh
git clone git@github.com:mlavergn/zigstorage.git
cd zigstorage
make build
```

**`swift build` on its own does not work, by design** — the Swift package finds the static
library through a pkg-config descriptor that only the Makefile points at. Always go
through `make`. Nothing is installed and no binaries are distributed; every artifact stays
under the build directory.

```sh
make validate    # clean, format, lint, build, test — both toolchains
make test        # zig build test, then swift test
make linux       # cross-compile check
make windows     # cross-compile check
make cli         # build and run the command-line walkthrough
make web         # serve the web demo on a random loopback port
make xcframework # zig-out/CZigStorage.xcframework, for macOS and iOS (needs ../zig17)
```

`make xcframework` packages the static library for Apple Silicon macOS, iOS and the
iOS simulator, with the C header and module map, as `zig-out/CZigStorage.xcframework`.
A Swift package or Xcode project can use it as `.binaryTarget(name: "CZigStorage", ...)`
and import `CZigStorage` exactly as the in-tree `systemLibrary` target does. The consumer
links CoreFoundation itself, which any Foundation app already does. Stock Zig 0.17.1
compiles the library for iOS, but its standard library finds no trusted root
certificates there, so every `https://` request would fail; the target builds with the
patched `0.17.1+1` toolchain from `../zig17` instead (`make xcframework ZIG17=/path/to/zig` to point elsewhere);
`zig build xcframework` on a stock toolchain fails saying so. The slices are arm64 only,
so an Xcode build for "Any iOS Simulator Device" needs `ARCHS=arm64`. The bundle is built
under `zig-out/` like everything else; nothing publishes it.

`make web` exercises the library by hand over HTTP — create, read, update, delete and
list byte assets, plus a JSON store where each top-level key belongs to a different
caller. It stores everything in `memory://`, so a run leaves nothing on disk, and it opens
a browser at the address it prints. Pin the port with `make web WEB_PORT=9000`, and set
`ZIGSTORAGE_WEB_OPEN=0` to suppress the browser.

The demo can also reach the real filesystem, to exercise `file://`. That is **off until
you turn it on**, and the switch is enforced by the server rather than the page: reads and
listing then cover the launch directory, while writes and deletes stay inside a
`zigstorage-demo/` subdirectory of it. Loopback only, no authentication — the gate guards
against accident, not against anything that can already reach the port.

## Configuration

The library reads no configuration files and no environment variables of its own;
everything arrives as an argument, and no secrets are involved. The demos are not the
library: the web demo reads `ZIGSTORAGE_WEB_PORT` and `ZIGSTORAGE_WEB_OPEN`, the
walkthrough reads `TMPDIR`, and `make docs` reads `DOCS_PORT`.

- **`environ`** — handed to `Node.init` as a capability, because `std.Io` exposes no
  environment access. `container://` resolves its directory through it, and `file://`
  resolves a `~`. Pass `.{ .block = .empty }` when neither is used.
- **`file://` home addresses** — `~/notes.txt` resolves against the home directory. The
  marker is the **authority**, so the address is spelled `file://~/notes.txt`;
  `file:///~/notes.txt` is the absolute path `/~/notes.txt`, which is what keeps a
  directory actually named `~` reachable.
- **`file://` confinement** — opt in with `FileBackend.initRooted`, or `setRoot` later,
  and every address resolves beneath that root with escapes refused. Use it when the path
  comes from somewhere you do not control.
- **Per-call overrides** — `container://`'s directory and `bundle://`'s bundle, via
  `StorageContainerService(applicationSupport:)` and `StorageBundleService(bundle:)` in
  Swift, or `container_root` and `bundle_path` on the C `Options` struct.
- **Request timeout** — `http://` requests are **unbounded** unless asked otherwise:
  `StorageHttpService(timeout:)`, `timeout_ms` on `Options`, or `HttpBackend.timeout_ms`.
  Zero means no bound and is the default, so a server that stalls blocks indefinitely.
- **Response size** — `http://` reads are not size-capped, and a whole-body read accepts
  a compressed transfer, so a hostile server can make a small response expand into a
  very large allocation. Use `streamTo` into a bounded writer when the server is not
  trusted; a cap is planned (see CLAUDE.md, "Not yet implemented").
- **Diagnostics** — `zigstorage_set_log_level` and `zigstorage_set_log_callback`
  redirect the scoped logger, which otherwise writes to stderr.

## Usage

Zig — a node is the whole API. Nothing else is constructed:

```zig
var node = try mod.Node.init(allocator, io, environ, "file:///tmp/settings.json");
defer node.deinit();
// From a filesystem path instead of a URL: resolves relative paths against the
// current directory and percent-encodes, so `100%.txt` names that file.
// var node = try mod.Node.initPath(allocator, io, environ, "notes/100%.txt");

try node.open();          // stage a replacement
try node.append("{}");    // build it
try node.save();          // commit, atomically

const bytes = try node.read(.all);
defer allocator.free(bytes);

// An exclusive session: waits until no other exclusive session on the asset,
// in this process or another, is open, so a read-modify-write loses nothing
// (file:// and container://).
node.create_mode = 0o600;               // files this node creates are private
try node.openExclusive();
defer node.close();                     // discards and lets go, unless saved
const current = try node.read(.all);    // nobody else's exclusive commit lands now
try node.append(try edit(current));
try node.save();                        // commits atomically and lets go

// A raw file for a child's stderr, written in place, outside sessions.
const log_file = try node.openFile(.{ .mode = .append, .create = true });
defer log_file.close(io);

// The real address behind a link, as a node.
var real = try node.resolve();
defer real.deinit();

// A link itself: made (atomically replacing what is there) and read, never followed.
try node.createLink("/Applications/Tool.app/Contents/MacOS/Tool");
const target = try node.readLink(); // null for an entry that is no link
defer if (target) |text| allocator.free(text);

// The asset as a pull reader, for a decompressor or parser.
var buffer: [4096]u8 = undefined;
var reader = node.reader(0, &buffer);
// ... read from &reader.interface; reader.err holds a storage failure.

// The same kept open until deinit: on a file, no reopen per fill, seeks included.
var held = try node.pinnedReader(0, &buffer);
defer held.deinit();
// ... read from &held.interface; held.seekTo(offset) moves without reopening.

// One node into another as a session behind a push writer: nothing is visible
// until finish, so a failed download leaves the destination as it was.
var progress: mod.Progress = .{};
source.progress = &progress; // polled from anywhere; http(s):// reports
var into = try dest.writer(&buffer);
defer into.deinit();
try source.streamTo(&into.interface, .all);
try into.finish();
```

Swift — the same shape, exactly as in the SPM:

```swift
let node: StorageNode = try StorageNode(url)
try await node.replace(data: Data("{}".utf8))
let bytes: Data = try await node.read()

let log: StorageNode = try StorageNode(path: "logs/run.log")
let handle: FileHandle = try log.openFile(mode: .append, create: true)
let real: StorageNode = try await log.resolved()
```

## Architecture

```
src/         the Zig library — one primary type per file, barrel imports via module.zig
  macos/     what the library asks of Darwin (CoreFoundation, statfs)
  linux/     ... of Linux and other POSIX targets
  windows/   ... of Windows
cli/         the Zig command-line walkthrough
web/         the web demo — a server exercising the library over HTTP
include/     C-FFI header, module map, pkg-config template
Sources/     the Swift wrapper
Tests/       Swift tests, and the committed fixture bundle
```

Three stacked layers, each consuming the one below it:

| Layer | What it is |
| --- | --- |
| `src/` | The Zig library — async, cancelable, `std.Io`-driven. macOS, Linux, Windows. |
| `include/` | A hand-written C-FFI header and module map — opaque handles, `int` error codes. |
| `Sources/ZigStorage/` | A Swift wrapper over the FFI restoring `async` / `AsyncThrowingStream`. macOS only. |

Every operation is a method on `Node`: `read`, `streamTo`, `open`, `close`, `isOpen`,
`write`, `append`, `truncate`, `save`, `enumerate`, `fetchAttributes`, `remove`, `moveTo`,
`exists`, `isEmpty`, and three directory operations beyond the SPM — `createDirectory`
(with its parents, and an optional mode on the leaf), `setPermissions` (a POSIX mode), and
`list` (the immediate children, directories included). Those three are real on `file://`
and `container://`, modelled on `memory://`, and `Unsupported` on `bundle://` and
`http://`; they cross C and Swift like the rest. `removeTree` removes a directory and
everything beneath it without following links; `remove` stays asset-only.
`removeTemps(older_than)` sweeps a directory of the hidden session temp files (and
`createLink`'s temp links) a killed process left behind, only those unmodified for longer
than `older_than` (Zig-only for now). `createLink(target)` makes the address a symbolic
link, atomically replacing a link or asset there, and `readLink` reads one without
following it (unrooted `file://` makes links, any `file://` reads them; Zig-only for
now). Replacing an asset is a session —
`open` stages, `write`/`append` build, `save` commits atomically — while the same
mutators outside a session edit in place.
`openExclusive` opens an exclusive session: one that first takes the asset's lock (an OS
file lock on a hidden lock file beside it, let go when the session ends or its holder
exits), so writers that each read, edit and commit queue instead of losing each other's
changes (`file://` and `container://`, Zig-only for now). The lock file opens only to
those who may write the asset, so a reader cannot hold every writer off. `create_mode`
sets the POSIX mode of every file a node creates (a new asset, a raw file), from the
moment it is created; an existing asset keeps its own (Zig-only for now). Two adapters give a
node a `std.Io` shape without adding an operation, and so stay Zig-only: `reader` (a pull
reader built on ranged reads), `pinnedReader` (the same, kept open until its `deinit`:
one file handle held and filled by positional reads where the backend has files, ranged
reads elsewhere) and `writer` (a push writer built on a session). So do
`streamFrom`, which drains a `std.Io.Reader` into a session, and `replaceWith`, which
replaces an asset's whole body with a list of parts atomically. `Progress` counts an `http://` transfer for a watcher that polls;
it is Zig-only for now. A whole-body `http://` read accepts a `gzip`/`deflate` transfer
and hands out the bytes as stored. `JsonFormat` sits on top and works unchanged over
every backend; `ZonFormat` (Zig-only) does the same in ZON, with the same entries and
rules, for a Zig program's configuration.

Everything operating-system-specific sits behind one `Platform` interface with an
implementation per folder, chosen at compile time; a test holds the three to identical
declarations, so a platform cannot drift from the others unnoticed.

`src/backend_conformance.zig` is the executable specification, generic over the backend and run
against each writable local one, so a behavioural change has to hold everywhere or the
build fails.

Backend semantics, addressing rules, concurrency and the internal conventions are in
[CLAUDE.md](CLAUDE.md).
