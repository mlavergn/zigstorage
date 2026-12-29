# Zig Storage

> One API for bytes wherever they live — memory, disk, the app container, bundled
> resources or an HTTP endpoint — from Zig, C or Swift.

## Overview

Zig Storage is byte storage behind a single interface. You address a resource by URL,
and the URL's scheme picks where the bytes live:

| Scheme | Where the bytes live | Platforms |
| --- | --- | --- |
| `memory://` | An in-process store shared by every node, for caches and tests | All |
| `file://` | The real filesystem, optionally confined beneath a root directory | All |
| `container://` | This application's per-user data directory | All |
| `bundle://` | Read-only resources shipped inside the app bundle | macOS |
| `http://`, `https://` | A remote object store (`GET`, `PUT`, `DELETE`) | All |

A **`Node`** is the whole API: one address and every operation on it. Code written against
a node works unchanged over every backend, so a settings file can move from `memory://` in
tests to `container://` in production to `https://` in the cloud without changing the code
that reads it.

**It is storage, not an HTTP client.** `http://` and `https://` are one more place a
node's bytes can live: read the object at a URL, write it, delete it. HTTP itself
(custom request headers, authentication, cookies, extra trusted certificates, SSE,
WebSockets, JSON-RPC) belongs to [zighttpx](https://github.com/mlavergn/zighttpx), which
extends Zig's `std.http`, or to `std.http.Client` used directly.

It began as a Zig 0.17.1 port of the pure-Swift `ZigStorage` package and keeps that
package's behaviour. A Swift wrapper restores its `async` API, so existing Swift callers
mostly compile unchanged ([MIGRATE.md](MIGRATE.md) lists what differs).

## Features

- **Atomic replacement.** Opening a node stages a new copy of the asset. Writes build it,
  and `save` flushes it and renames it into place, so a reader never sees a half-written file.
- **Exclusive sessions.** Writers that each read, edit and commit the same file (a
  settings file, an index) queue behind an OS file lock instead of overwriting each
  other's changes. This works across processes.
- **Streaming.** Large assets stream in and out without being loaded whole. One node can
  stream straight into another, for example an HTTP download into a file, with nothing
  visible at the destination until it completes.
- **Directories, paths, links and raw files.** You can create, list, re-mode and remove
  directory trees. You can address a plain filesystem path, follow or create symbolic
  links, and hand a child process a real file handle.
- **Safe addressing.** Each address has exactly one canonical spelling, and that spelling
  is its identity. Beneath a confined root, a `..` or a symbolic link that leads outside it
  is refused. URLs carrying credentials or fragments are rejected outright.
- **Remote objects stored safely.** Reading or writing an object at a URL can take an
  optional timeout and size cap. Redirects are followed only for reads and never from
  `https` down to `http`. Compressed objects are decoded as they are read, and a poller can
  watch a transfer's progress.
- **Format layers.** `JsonFormat` loads and saves typed values, or a single top-level key,
  so several components can share one file, each owning its own key. Output is
  byte-stable. `ZonFormat` does the same in Zig's own ZON syntax.
- **Async and thread-safe.** The core is built on `std.Io`, so the caller chooses how
  operations run and can cancel them. It is safe to call from any thread.

## Three layers

| Layer | Directory | What it is |
| --- | --- | --- |
| Zig library | `src/` | The implementation: async, cancelable and `std.Io`-driven. macOS, Linux and Windows. |
| C library | `include/` | A static library (`zigstorage_c`) with a hand-written header: opaque handles, completion callbacks and integer error codes. |
| Swift package | `Sources/ZigStorage/` | `StorageNode` and its services over the C library, with `async`/`await` and `AsyncThrowingStream`. macOS only. |

Most features are available in all three layers. A few are newer and so far Zig-only:

| Capability | Zig | C | Swift |
| --- | :-: | :-: | :-: |
| Reads, writes, atomic sessions, streaming, attributes, move, remove | ✓ | ✓ | ✓ |
| Directories (`createDirectory`, `list`, `setPermissions`, `removeTree`), free space | ✓ | ✓ | ✓ |
| Paths, raw file handles, resolving links | ✓ | ✓ | ✓ |
| JSON format | ✓ | ✓ | ✓ |
| ZON format | ✓ | — | — |
| Exclusive sessions, creation mode, making and reading links, temp-file sweep, progress | ✓ | planned | planned |
| `std.Io` reader and writer adapters | ✓ | — | — |
| An Apple app group's folder (`AppGroup.directory`) | ✓ | — | — |

The `std.Io` adapters are Zig-only by design: C and Swift already have the equivalent
operations, ranged reads and sessions.

## Requirements

- **Zig 0.17.1.** You also need `zlint` for `make lint`.
- **Swift 6.2 or later** on macOS 26 for the wrapper, with SwiftFormat and SwiftLint.
- **`python3`.** The `http://` tests run against a small local fixture server.
- A `../styleguide` checkout beside this one. It supplies the `format`, `lint` and
  `validate` targets.

Supported platforms are macOS on Apple Silicon, Linux and Windows.
The Swift wrapper and `bundle://` are macOS-only.

## Getting started

```sh
git clone git@github.com:mlavergn/zigstorage.git
cd zigstorage
make build       # the Zig library, then the Swift wrapper
make test        # both test suites
make validate    # clean, format, lint, build and test: the full gate
```

Build through `make` only: `swift build` on its own cannot find the Zig library.

### Using it from Zig

Add the dependency to `build.zig.zon`:

```sh
zig fetch --save git+https://github.com/mlavergn/zigstorage#<tag>
```

Then import its module in `build.zig`:

```zig
const zigstorage = b.dependency("zigstorage", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zigstorage", zigstorage.module("zigstorage"));
```

```zig
const mod = @import("zigstorage");
const Window = struct { width: u32 = 0, height: u32 = 0 };

var node = try mod.Node.init(allocator, io, environ, "container:///settings.json");
defer node.deinit();

// Replace the asset atomically: stage, build, commit.
try node.open();
try node.append("{\"theme\":\"dark\"}");
try node.save();

// Read it back.
const bytes = try node.read(.all);
defer allocator.free(bytes);

// Or work with typed values; several components can share one file, one key each.
_ = mod.JsonFormat.setKey(&node, "window", .{ .width = 1280, .height = 800 });
if (mod.JsonFormat.getKey(&node, "window", Window)) |parsed| {
    defer parsed.deinit();
    // use parsed.value
}
```

`environ` is the process environment, passed in explicitly. `container://` and
`file://~` use it to find the user's directories, and
`.{ .block = .empty }` is fine when neither is used.

The home behind `file://~` (and `Home`) is `HOME`, except on Windows, where it is
always `USERPROFILE`. Windows never sets `HOME`, but Git Bash, MSYS2, Cygwin or the
user may, and MSYS2's points elsewhere (`C:\msys64\home\<user>`), so a program finds
the same home whether it is started from a shell or from Explorer. Before 2.8.1,
Windows took `HOME` first when it was set; a program that kept files under a
shell's `HOME` finds them under `USERPROFILE` from 2.8.1 on.

### Using it from Swift

```swift
import ZigStorage

let node: StorageNode = try StorageNode(url)
try await node.replace(data: Data("{}".utf8))
let bytes: Data = try await node.read()

for try await chunk in node.stream() {
    consume(chunk)
}

let saved: Bool = await StorageJSONFormat.updateKey(settings, forKey: "window", in: node)
```

### Using it from C

Link the static library `zigstorage_c` and include `include/zigstorage.h`. `zig build`
writes a pkg-config file for both into `zig-out/lib/pkgconfig`. Call `zigstorage_init`
once. Operations then take a node handle from `zigstorage_node_create` and report
through a completion callback.

For Apple platforms, `make xcframework` builds `zig-out/CZigStorage.xcframework`
(arm64 slices for macOS, iOS and the iOS simulator), which a Swift package or Xcode
project can use as a `.binaryTarget`. It needs the patched toolchain in `../zig17`.

## Demos

```sh
make cli              # a command-line walkthrough of every operation
make web              # a web UI for browsing and editing assets in a browser
make run-demo-swift   # the Swift walkthrough
make docs             # generated API docs, served locally
```

The web demo keeps everything in `memory://` unless you turn on its filesystem mode, so a
run leaves nothing on disk. It binds to loopback only; pin its port with
`make web WEB_PORT=9000`.

## Configuration

The library reads no configuration files and no environment variables of its own.
Everything arrives as an argument:

- **Confinement**: root `file://` beneath a directory when paths come from somewhere you
  do not trust.
- **Overrides**: an alternate container directory or bundle per call.
- **HTTP limits**: a request timeout and a response-size cap. Both are off by default.
- **Logging**: a log level and a log callback, which otherwise write to stderr.

## Project status

The version is set in `build.zig.zon`. Both test suites run on macOS. Linux (x86_64 and
32-bit ARM) and Windows are covered by cross-compiling the library, demos and test
binaries.
Nothing is published as a binary: every artifact is built locally under `zig-out/`.

Not yet supported:
- Proxies for `http://`.
- An S3 backend.
- Compare-and-swap writes.
- Moving a directory across filesystems.

## Documentation

- [AGENTS.md](AGENTS.md): the technical reference, covering the build, module layout,
  backend semantics, addressing rules, concurrency, the C boundary and conventions.
- [MIGRATE.md](MIGRATE.md): moving from the pure-Swift package.
- `make docs`: API documentation generated from the source.

## License

MIT. See [LICENSE](LICENSE).
