# AGENTS.md

This file provides guidance to coding agents when working with code in this repository.

## Project

Zig Storage is a Zig 0.17.1 port of the Swift `ZigStorage` SPM: byte storage over
scheme-routed backends (`memory`, `file`, `container`, `bundle`, `http`/`https`) behind
one interface, with a JSON (and, Zig-only, ZON) format layer on top. Three stacked layers — the Zig library,
a C-FFI, and a Swift wrapper restoring the SPM's `async` API.

Targets macOS (Apple Silicon), Linux and Windows; the Swift wrapper and `bundle://` are
macOS-only. The Swift package is tools 6.2, macOS 26, Swift 5 language mode; the
product, module and test target are `ZigStorage`, `ZigStorageDemo` is the Swift
walkthrough, and `CZigStorage` is the `systemLibrary` over `include/`.

- **`README.md` is the overview; this file is the implementation.** The README says
  what the project is, what it offers, how to build and use it, and which layer has
  which capability — no mechanism. Semantics, rationale, edge cases and conventions go
  here. A change that adds or moves a capability updates the README's availability
  table; a change that alters how something works updates this file. `MIGRATE.md` is
  the porting guide from the pure-Swift package.
- **The library reads no configuration file and no environment variable of its own.**
  Everything arrives as an argument (`Environ` on `Node.init`, `Options` across C, a
  service's initialiser in Swift). Only the demos and the build read the environment
  (see Build / Test).
- **`../swiftstorage` is the behavioural spec.** Read its `CLAUDE.md` and the relevant
  `Sources/ZigStorage/*.swift` before changing semantics — error mapping and edge
  cases come from there. Never modify it.
- **The Swift wrapper, not the Zig API, restores the Swift-facing shape.** Never contort
  the Zig layer to suit the boundary.
- **Storage, not an HTTP client.** `http://`/`https://` is one transport for a node's
  bytes (read, write, delete the object at a URL), so it has only what storing needs.
  Never add HTTP-client features here: request headers, authentication, cookies, extra
  trusted CAs or other TLS trust settings, SSE, WebSockets. Those belong to `../zighttpx`,
  which extends `std.http` (its HTTPS client already takes extra CAs,
  `Config.client_ca_file`), or to `std.http.Client` in the caller. A caller that needs
  them fetches through zighttpx and stores the bytes through a node. (A trust-roots
  setter was once added here for a tvOS app and taken out again.)

## Build / Test

Always drive builds through the Makefile — never raw `zig build` or `swift build`.

```sh
make validate              # the gate: clean, format, lint, build, test, both toolchains
make build                 # zig build, then swift build (the default goal adds format, test)
make release               # zig build -Doptimize=safe
make test                  # zig build test, then swift test
make test-zig              # Zig tests only
make linux / make windows  # cross-compile checks, tests included; linux adds 32-bit ARM
make cli                   # build and run the command-line walkthrough
make web                   # build and serve the web demo (WEB_PORT=9000 to pin the port)
make run-demo-swift        # the Swift walkthrough (ZigStorageDemo)
make docs                  # Zig docs (private decls included) on DOCS_PORT (8080)
make docs-swift            # DocC docs, internal symbols included, on DOCS_SWIFT_PORT (8081)
make xcframework           # zig-out/CZigStorage.xcframework, built with ../zig17's toolchain
make tag                   # tag build.zig.zon's version and push it
```

- Run `make validate` before considering a change done.
- **`make linux` and `make windows` are not in `validate`.** Run them by hand at every
  milestone; they are the only Linux/Windows coverage there is. Both compile the test
  binaries too (`test-exe`), since test-only code is otherwise never type-checked off
  the host — the first run found two fake-environment helpers that had never compiled
  for Windows. `make linux` also builds `arm-linux-musleabihf`, a 32-bit target with no
  64-bit atomic read-modify-write, the class of break v1.9.1 fixed.
- **A test that fakes the environment skips on Windows**: `std.process.Environ` there
  can only name the real process environment, so there is no block to stand in for.
- **Neither demo is in `validate`**, and `zig build` alone compiles neither `cli/` nor
  `web/`. Run them by hand after touching either directory — `make cli` / `make web`
  build and run; there is no build-only Make target (`make linux` / `make windows`
  compile them through the `cli-exe` / `web-exe` steps). Their *tests* run in
  `make test-zig`, but a test is not a compile of the executable.
- **What the demos read from the environment.** `web/` takes its port from
  `ZIGSTORAGE_WEB_PORT` (the Makefile passes `WEB_PORT`; empty picks a random port in
  the user range, so several can run side by side) and opens a browser unless
  `ZIGSTORAGE_WEB_OPEN` is `0`. `cli/` finds its scratch directory in `TMPDIR`, `TEMP`,
  then `TMP`, since `/tmp` does not exist on Windows.
- **`web/` stores in `memory://` until its disk gate is opened**, so a run leaves nothing
  on disk. The gate is enforced by the server, not the page: with it open, reads and
  listing cover the launch directory, while writes and deletes are confined to its
  `zigstorage-demo/` subdirectory. Loopback only, no authentication — the gate guards
  against accident, not against anything that can already reach the port.
- **`swift build` alone does not work, by design.** The Swift package finds the static
  library through a pkg-config file `zig build` writes into `zig-out/lib/pkgconfig`, and
  the Makefile is what sets `PKG_CONFIG_PATH`. Nothing installs outside the build tree.
- **`make test-zig` starts a Python HTTP fixture** (`scripts/http_fixture.py`) for the
  `http://` tests and publishes its port through `ZIGSTORAGE_HTTP_FIXTURE_PORT`. Raw
  `zig build test` finds it unset and fails rather than skipping the request path.
- **`format`, `lint` and `validate` come from `../styleguide/Makefile.in`.** `make format` runs
  `zig fmt` (build.zig, `src cli web`, build.zig.zon) and `swiftformat` over `Sources Tests`;
  `make lint` runs `zlintpre`, `zlint -c ../styleguide -S --deny-warnings`, then
  `swiftlint lint --strict` over `Sources Tests`. Any finding or warning fails.
- **`build.zig.zon`'s `.version` is the single source of truth**, read by `build.zig`, the
  FFI and `make tag`, so nothing can drift.
- **The static library is installed with plain `b.installArtifact`.** Zig 0.17
  8-byte-aligns archive members, so Apple's linker takes the archive as built; the
  `zigbuildx.Archive` re-lay that 0.16 needed is gone.
- **The pkg-config file names both directories absolute and escaped**: the library at
  `<source root>/zig-out/lib`, the headers at `<source root>/include`, spaces and
  backslashes escaped. The install prefix exists only once a step runs, so `build.zig`
  cannot write it; `zig-out` is the default, and the Makefile's `PKG_CONFIG_PATH` assumes
  it too. It once located the library through `${pcfiledir}`, which SwiftPM substitutes
  unescaped: under `/Volumes/Macintosh HD` the `-L` split at the space and nothing linked.
- **Every compile step goes through `zigbuildx.Xcode`**: one `initFor(b, target)` handle,
  `linkFramework` for CoreFoundation (it adds the SDK paths a floored, non-native target
  loses, and does nothing off Apple), and `configure` on each library, executable and
  test, which gives iOS, tvOS, visionOS and watchOS the SDK's C library. Those platforms
  are not supported targets. Stock 0.17.1 compiles for them — `../zig17` fix 1, a
  `std.Io.Threaded` compile error, went upstream; `-Dtarget=aarch64-ios` and
  `aarch64-ios-simulator` build the library, `cli-exe`, `web-exe` and `test-exe` — but
  its std finds no trusted roots there (`../zig17` fix 4), so every `https://` request
  fails at runtime. `../zig17`'s `0.17.1+1` toolchain carries that fix.
- **`zig build xcframework` assembles `zig-out/CZigStorage.xcframework`** through
  `Xcode.addXcframework`: arm64 slices for macOS (at the build's macOS floor), iOS and
  the iOS simulator, each its own module and `initFor` handle, with `include/` as the
  headers, so it imports as `CZigStorage` like the `systemLibrary` target. It is off the
  default install and out of `validate`. The step reports a failure rather than declaring
  slices off a macOS host, on a stock toolchain (`builtin.zig_version.build == null`;
  `../zig17` reports `0.17.1+1`), whose iOS slices would fail every `https://` request,
  and when `xcrun` has no SDK for a slice. That last one is
  probed with `darwin.getSdk` first, since `initFor` would fail the whole configure, and it
  poisons the configure cache. A stock `make validate` therefore never runs `xcrun` for
  iOS. `make xcframework` runs it with `ZIG17` (`../zig17/stage/zig/zig`). Checked by
  linking it as a `.binaryTarget` for macOS (and running it), iOS and the iOS simulator.
  It changes nothing about the Swift package here, which still links through pkg-config.
  A consumer links CoreFoundation itself (any Foundation app already does), points
  `make xcframework ZIG17=/path/to/zig` at another patched toolchain if needed, and,
  the slices being arm64 only, builds "Any iOS Simulator Device" with `ARCHS=arm64`.
- **`zigbuildx` is the one Zig package dependency, and it is build-only** — imported from
  `build.zig` and nowhere else, pinned by `.url` + `.hash`, never `.path`. Moving it to a
  newer version is `zig fetch --save` and nothing else.

## Module layout

```
src/          the Zig library — one primary type per file, imports via module.zig
  macos/      Darwin's Platform, the CoreFoundation bindings, the Objective-C runtime found at run time
  linux/      Linux's (and every non-Darwin POSIX target's) Platform
  windows/    Windows's Platform
cli/          command-line walkthrough (make cli)
web/          web demo: a server whose every route is one call into Node or JsonFormat
include/      hand-written C header, module map, pkg-config template
Sources/      the Swift wrapper over the FFI
Tests/        Swift tests and the committed fixture bundle
scripts/      the Python HTTP test fixture
zig-out/      generated
README.md     the project overview (no implementation detail)
MIGRATE.md    porting guide from the pure-Swift package
```

- `src/node.zig` is the entry point to everything; `src/ffi.zig` is the C surface.
- `src/backend_conformance.zig` is the executable specification — test-only, and exported from
  the barrel only because that is a sibling test's sole route to it. `src/scratch.zig`
  (`Scratch`, a temporary directory by its real path) is test-only on the same terms;
  a test that touches disk uses it rather than its own `realPathFileAlloc` + `join`.
- **Everything the library asks of an operating system goes through `mod.Platform`**,
  chosen at compile time from `src/macos`, `src/linux` or `src/windows`, each a barrel
  exporting one `Platform` struct. No other file branches on the OS, with one agreed
  exception: the address grammar (`NodeUrl.initOn`, `isConfinedOn`, `Home.lookup`,
  `writeSegments`) takes the platform as a `windows: bool` parameter so every host tests
  every spelling. A new OS call is a method on all three `Platform`s, never an
  `if (mod.Platform.is_windows)` in a backend; where an OS lacks the capability its method says so
  (`null`, a no-op, `Unsupported`).
- **The three `Platform`s declare one interface, held by a test.** "every platform
  declares one interface" in `src/module.zig` compares their public declarations by
  *type*, so a signature drifting on one fails on every host rather than at a
  cross-compile. That is why every error set there is explicit: two inferred `!void`s
  are different types. The one difference allowed is an empty error set: a platform
  (or a backend) that cannot fail returns `error{}!T`, which zlint's
  `useless-error-return` requires and which keeps every caller's `try` compiling;
  dropping the error union would break those callers off the host. All three folders are
  always imported, so what does not touch the OS — the Windows path spelling, each
  container layout — is tested on every host; the rest is analysed only where selected.
  A platform file imports the library as `mod.zigstorage`, the way `web/` does.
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
  `list` opens with `zigstorage_list_open` and reads back through the
  `enumerate_next`/`enumerate_close` pair; `create_directory` spells its optional mode
  as `mode` plus `has_mode`.
- **`Home` is the one home-directory rule** (`USERPROFILE` on Windows, `HOME` elsewhere;
  an empty value is absent), public so the consumers resolve a home as `file://~` does:
  `Home.alloc` from a `std.process.Environ`, `Home.fromMap` (borrowed) from a
  `std.process.Environ.Map`. Windows never sets `HOME`; a ported shell (Git Bash, MSYS2,
  Cygwin) or the user may, and MSYS2's is `C:\msys64\home\<user>`, so `Home` never
  reads it there: a program finds one home whether started from a shell or from
  Explorer. zigbuildx's `InstallPath.home` follows the same rule. Changed in 2.8.1:
  earlier versions took `HOME` first on Windows when it was set.
- **`AppGroup.directory` names an Apple app group's folder** (added 2026-12-03 for an
  iOS/tvOS app that shares its data with extensions and a previous build): a value
  the host roots its storage at, as `Home`, never a scheme. Each `Platform` declares
  `appGroupDirectory`; Linux and Windows answer null. Darwin asks Foundation
  (`NSFileManager`'s `containerURLForSecurityApplicationGroupIdentifier:`) through
  `ObjectiveC`, since CoreFoundation has no such lookup and the C function beneath
  Foundation's (`container_create_or_lookup_app_group_path_by_app_group_identifier`,
  libsystem_containermanager) is private, unheadered SPI; an iOS group folder's name
  is a system-chosen UUID, so it cannot be computed either. `ObjectiveC` finds the
  runtime's functions with `dlsym(RTLD_DEFAULT)` (loaded with CoreFoundation) and
  `dlopen`s Foundation only when `NSFileManager` is missing, so nothing links libobjc
  or Foundation; the identifier crosses as a CFString and the answer as a CFURL
  (toll-free bridged), inside an autorelease pool. iOS and tvOS answer only for a
  group the app is signed with; a Mac answers for any group and may create the
  folder, so on Apple the tests pass it only identifiers refused before the lookup
  (empty, not UTF-8), check the real lookup off Apple, and check the runtime resolves
  on Darwin.
- **Paths, raw files and links go beyond the SPM too (1.8.0), for the same consumers.**
  `Node.initPath` addresses a filesystem path (no cwd read for an absolute one; each
  segment escaped by `NodeUrl.writeFileUrl`/`writePathUrl`). `Node.openFile(.{ .mode =
  .read | .write | .append, .create, .truncate })` hands out a `std.Io.File` the caller
  closes — in place, outside sessions, so `write`/`append` are `Busy` while the node has a
  session open; `append` is end-at-open, not `O_APPEND` (`std.Io` has none). `Node.resolve`
  follows every link and returns a node in the same scheme and confinement; a
  `container://` link leading out is `InvalidUrl`. Both are `file://`/`container://` only;
  the other schemes report `Unsupported` (`BackendConformance.runFileUnsupported`). In C they are
  `zigstorage_node_create_path`, `zigstorage_open_file` (synchronous;
  `zigstorage_file` is an `int` on POSIX and a `HANDLE` on Windows) and
  `zigstorage_resolve` (the address as text, like `move`); in Swift
  `StorageNode(path:)`, `openFile(mode:create:truncate:)` → `FileHandle`, and `resolved()`.
- **`createLink(target)` and `readLink` make and read a symbolic link (2.7.0)**; ziggit
  reads its `zg` command's link with `readLink`. `createLink` stores `target` as given
  (relative or absolute, need not exist), made under a session's temp name beside the
  address and moved over it with `Platform.replace`, so a link or asset there is replaced
  in one step; a directory there is `NotADirectory`, an empty target `InvalidUrl`.
  `readLink` examines the leaf without following it: the target as stored, `null` for an
  entry that is no link, `NotFound` for nothing. **It reads into a 4096-byte stack
  buffer on every platform** (`link_target_bytes`, Linux's `PATH_MAX`), not std's
  `max_path_bytes`, which is near 98 KiB on Windows; a target that fills it is
  `Permanent`, since `readlink(2)` truncates silently. Linux and Darwin cap a target
  below that, so only a Windows target past it is refused. Unrooted `file://` makes links
  (a rooted one refuses with `Unsupported`, since a target is not confined); any
  `file://` reads them; `container://`, `memory://`, `bundle://` and `http://` report
  `Unsupported` (`BackendConformance.runFileUnsupported` holds the last three). Zig-only
  so far.
- **`remove` unlinks a link as the entry it is**, examining the leaf without following
  it, so a dangling link — which a following stat calls absent — and a link to a
  directory are both removable, as with `rm`.
- **A directory never moves onto an asset or inside itself**: `NotADirectory` for the
  first (on `memory://` both would answer at one address), `InvalidUrl` for the second
  on every backend (`rename(2)`'s `EINVAL`, which maps onto nothing of its own).
- **`removeTemps(older_than)` sweeps stale session temp files** (2.4.0). A session's
  temp file outlives a process killed or `exec`-replaced between `open` and
  `save`/`close`, and `list`/`enumerate` hide it, so a caller can't find it otherwise.
  One level, `file://` and `container://` only (`memory://` has none and returns 0;
  `bundle://`/`http://` are `Unsupported`, held by `BackendConformance.runDirectoryUnsupported`),
  names collected before any delete, and only regular files — and the links `createLink`
  stages under the same name, unlinked rather than followed — unmodified for longer than
  `older_than` go, so another process's open session is safe. The mtime comes from
  `Dir.statFile` without following links (libc `fstatat` where `statx` is missing).
- **`openExclusive` is the exclusive session (2.5.0)**, for a read-modify-write of an
  asset several writers change (a settings file, an index): `open`, once the asset's lock
  is taken. `read` inside it returns the contents as they stand (a session never changes
  what `read` sees), `save` commits and `close` discards, and either one lets the lock go;
  so does discarding on `deinit`. The lock is the session's own state
  (`StagedWrite.exclusive`), taken before staging and outside the backend's `lock`, which
  the node's other operations need while it waits; a node with a session already open is
  refused (`Permanent`) *before* the wait, or it would wait on its own lock for ever. A
  backend holds one session, so `runExclusive` takes a second backend for the second
  writer. The lock is an exclusive OS lock (std's `.lock = .exclusive`: `flock`/`O_EXLOCK`,
  `LockFileEx`) on a lock file beside the asset, `.zigstorage-<16 hex of SHA-256 of the
  name>.lock` (`isLockName` matches exactly that shape, so an asset merely sharing the
  prefix and suffix still lists) — **never on the asset itself**, since a commit renames a
  new file onto the address and a lock on the old one would no longer stand for it.
  `flock` locks belong to an open file, not a process, so two nodes in one process exclude
  each other too.
  Advisory: a plain session or in-place write is not held off. The OS lets it go when its
  holder dies, so nothing stale is left (unlike an editor's swap file). Lock files, like
  temp files, are sidecars (`isSidecarName`): never listed or enumerated, and **never
  removed on their own** — not by `remove`, not by `removeTemps` (`removeTree` takes them
  with their directory): unlinking one while another process waits on it lets a third
  lock a fresh file, and two would hold the lock at once. **The lock file's name is
  predictable, so it is never opened through a link**: made with an exclusive create
  (which follows none), examined without following links, then opened read-only with
  `follow_symlinks = false`; a link or anything but a regular file there is `Permission`.
  A create that followed a planted link once made and locked a file outside the root,
  which checks only the asset's path. Its mode is read and write for the owner and for
  each other class (group, others) that may *write* the asset, nothing for the rest
  (`lockMode`), set exactly once held (`fitLock`, through the handle): `flock` holds
  through a read-only descriptor, so a lock anyone could read let any reader stop every
  writer (2.5.0 gave it the asset's mode, often `0644`). Who may write is read from the
  asset's own mode where it exists, else `create_mode` (`lockBasis`), else the lock file's
  own mode: it is made `0622`, which the umask narrows exactly as it will the asset's
  default, and no class can read it meanwhile — a fixed owner-only fallback locked group
  writers out under a `002` umask. A lock file already there is set to that mode by its
  owner; another user's keeps its own. **Setting a mode revokes nothing**: whoever opened
  a 2.5.0 lock keeps that descriptor and can lock through it, so such a lock file must be
  deleted, while no session holds it, to be safe. `openExclusive` resolves the path once and hands it to both the
  lock and `stage`, so a link swapped in between cannot set them on two files. The wait
  blocks, but ends with `Cancelled` when cancelled where the `Io` interrupts a blocked call
  (`std.Io.Threaded` on POSIX; Windows untested). Two spellings of one name on a
  case-insensitive volume take two locks. `file://` and `container://` only
  (`BackendConformance.runExclusive`); `memory://`, `bundle://` and `http://` report
  `Unsupported` (`runFileUnsupported`), as does a filesystem that keeps no file locks
  (`FileLocksUnsupported`, some NFS and FUSE mounts).
- **`Node.create_mode` (2.5.0) is the POSIX mode of every file a node creates**, a
  field set like `progress`, null for the platform default: a session's commit of an asset
  that did not exist (`open`, `openExclusive`, `streamFrom`, `writer`) and `openFile` with
  `create`; an exclusive session's lock file derives its narrower mode from it where the
  asset does not exist (`lockMode`, above). The file is *created* with it
  (`Platform.filePermissions`, the default on Windows, which has no POSIX mode), then set
  exactly on the handle, since the umask can only narrow; a staged temp file is never
  wider for a moment. An existing asset keeps its own mode, as a commit always did, and so does a file `openFile` finds there: its create is exclusive, so a file
  another process made meanwhile is not re-moded, and a dangling link is `NotFound` rather
  than created through. `container://`'s carrier node copies it. Ignored by the schemes
  with no files.
- **`removeTree` is the recursive removal; `remove` stays asset-only.** `NotFound` when
  absent, `NotADirectory` on an asset — or on a symlink, since the leaf is examined
  without following links — and `InvalidUrl` on an empty path, which names a root (the
  filesystem, a home, a container, the whole `memory://` store). On disk a `.` or `..`
  leaf is `InvalidUrl` too: it names a parent the empty check cannot see, and
  `deleteTree` on `<root>/.` emptied the root before failing on the last step. On disk it is
  `Dir.deleteTree`, which opens subdirectories with `follow_symlinks = false` and
  unlinks a link inside the tree rather than descending it; not atomic, not durable.
  `container://` refuses its own root before resolving, since the resolved path is
  indistinguishable from any other. `memory://` drops every key under the prefix in one
  lock hold (exact key wins → `NotADirectory`). `bundle://`/`http://` are `Unsupported`.
- **`availableSpace` (1.10.0) answers free bytes on the volume holding an address**, for a
  caller about to create there: `file://` and `container://` on Darwin (`statfs`, walking
  up to the nearest existing ancestor only while the path is missing — an unreachable one
  is `Permission`), null everywhere else, for unknown — but only once the address
  resolves, so an escaping one is `InvalidUrl` on every platform. In C it is
  `zigstorage_available_space`, answering in `Result.value` with `present` saying
  whether it is known; in Swift `availableSpace() -> UInt64?`.
- **`moveTo` follows `mv`** — an existing directory takes the asset inside it, anything
  else is a rename onto the destination — so it answers with a *new* node at wherever the
  asset landed, and the source node is finished. Same scheme only.
- **The address is frozen at `init` and is the identity.** No setter: it also selects the
  backend, and `eql`/`hash` would start disagreeing with themselves.
- **An address is canonicalised at `init`.** Escapes decode in and re-encode out by one
  rule, so `a b.json` and `a%20b.json` are one node. `node.url` is the canonical spelling
  and the thing to store; `absoluteString()` is display-only. Scheme and host are never
  absent — no routable scheme means `file://`, empty authority `localhost` — so
  `s3://bucket/key` resolves as a file address rather than erroring. **A text that
  fails to parse is a path only if it never claimed to be a URL**: one holding `://`, or
  opening with a routable scheme and a colon, is `InvalidUrl` (`https://h:99999/x` was
  once read as a path and written to disk). **Identity is the canonical text**, not the
  decoded one: decoding is lossy for delimiters, so `a%3Fb` and `a?b` once compared
  equal and a move between them did nothing.
- **A host is refused when it decodes to URL syntax** (`@ : / ? # [ ] \ %`, space, a
  control byte), except a bracketed IPv6 literal, which is written back verbatim. The
  canonical text re-encodes a host with the path's escaping, so `tok%3Asecret%40host`
  came back as live userinfo and `evil.com%2F.good.com` as a host it was never sent to.
  A query carrying a space or control byte is refused too: it reaches the request line
  verbatim, where CR/LF splits the request.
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
  stores nothing — and the store never evicts. **Directory matching is on the
  host-qualified path** (`scopedPath`: `host/path`), since keys carry the host and a
  bare path let `removeTree` on `memory://a/dir/` empty `memory://b/dir/` too; it also
  makes the root `host/`, a real directory that no byte operation accepts and a move
  nests into.
  Map, lock and allocator are container-level statics; the *session* is a field, belonging
  to the node that opened it. **The store's allocator is not the node's**: `self.allocator`
  for results the caller frees, `store_allocator` for what the map keeps — getting it wrong
  is a cross-allocator free. `MemoryBackend.reset` is for tests and destroys live nodes.
- **`file://`** — the real filesystem, positional reads, presence by `stat` (never an
  open, which blocks on a FIFO and fails on a mode-000 file), a FIFO refused by `read`
  and `streamTo` as `Unsupported` before the open (`openFile` still waits on one), sessions staged in a sibling
  temp file that is randomly named and created `.exclusive` (a predictable sibling can be
  pre-created as a symlink and written through) with the mode of the file it replaces, so
  a commit never widens a `0600` asset. The temp name is fixed-length
  (`.zigstorage-<hex>-<n>.tmp`, not the destination's name plus a suffix, which pushed a
  long name past `NAME_MAX`) and `isSidecarName` keeps it out of `list` and `enumerate`. **A `~` *authority* names the home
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
- **`http://`/`https://`** — an object store, not a filesystem, and not an HTTP client
  (see Project: HTTP features go to `../zighttpx`): whole-object `PUT`,
  `Content-Range` partial writes where supported, no listing, so `enumerate` is
  `Unsupported` and a non-zero `truncate` has no verb. The session *is* the atomicity
  story — the body is staged in memory and sent as one `PUT`, so an asset larger than
  memory cannot be written. **There is one client per `Io`** (`SharedClient`), found
  under a shared lock and added under an exclusive one: a client does all its I/O
  through the `Io` it was built with, so a single process-wide client ran every later
  caller through the first caller's — and an `Io` must outlive the client built for
  it. Each rescans its certificate store hourly, claimed by a `u32` compare-and-swap
  (no 64-bit atomics on 32-bit targets) — `std.http.Client` fixes the time
  certificates are judged against at its first scan, and these clients live as long
  as the process. **Redirects are followed by
  `transact`, not the client** (`redirect_behavior = .unhandled`): `GET` and `HEAD` follow
  up to three, within `http`/`https` and never from `https` down to `http`; `PUT` and
  `DELETE` never follow — the client would have followed a `DELETE`, which has no body —
  and report a redirect as `Permanent`. **The caller's range is cut from the body as it
  streams** (`streamBody`): a `200` that ignored `Range` has the offset dropped and the
  rest stopped at the length, and a `206` longer than asked is stopped too — so
  `streamTo` hands over the range even then, and `read` no longer rebases afterwards. A
  `PUT`'s response is drained so its connection is reused. A timeout reports
  `NotDurable` for every out-of-session mutation (`write`, `append`, `truncate`,
  `remove`, both halves of `move`) and `Transient` for a read or a session commit. A
  body that will not decode is `Permanent`, a dropped connection mid-body
  `Transient` (`Response.bodyErr` tells them apart), and an `append` to a server that
  announces no length `Permanent`, as in Swift. A compressed `HEAD`'s length is not
  the asset's, so it leaves `size` unknown. `save` holds the node lock
  across the commit `PUT` (the session exception), or a racing in-place `append` lands
  at a stale offset. `move` sends the source's content type, fetched with its body, not
  one inferred from the destination's name. The deadline runs on the monotonic `.awake`
  clock. A trailing slash is
  an ordinary address here unlike the other four. **Only a whole-body `GET` accepts a
  compressed transfer** (`gzip`/`deflate`, decoded on arrival, so the caller gets the
  asset's bytes); a ranged read, `HEAD` and every mutation send `identity`, because a
  range or a size is of the asset's bytes, and a compressed body's `Content-Length` is
  the encoding's. Requests are **unbounded** unless `timeout_ms` is set, and the bound
  covers the whole exchange. Bodies are **uncapped** unless `max_body_bytes` is set; the
  cap counts *decoded* bytes, so it bounds a gzip body's expansion (about 1000:1) as well
  as an endless chunked one, refuses an announced `Content-Length` past it before
  reading, and is `Permanent` when exceeded. Status mapping is the backend's boundary:
  `404`/`410`→`NotFound`, `401`/`403`→`Permission`,
  `409`/`412`→`AlreadyExists`, `408`/`429`/`502`/`503`/`504`→`Transient`,
  `501`→`Unsupported`, `416` on a ranged read → empty, any other 2xx a success (a
  proxy's `203`, a `207`), everything else `Permanent`.

**Joining onto a root confines nothing — `FileBackend.isConfined` is the rule that does.**
A path is not normalised on the way in: `..` survives canonicalisation and `%2e%2e`
decodes into one. Every rooted scheme runs the check before it joins, and an address that
would escape is `InvalidUrl`. This closed a real hole — `container:///../../etc/passwd`
under a container of `/tmp/pinned` resolved to `/etc/passwd`. On Windows `\` is a
separator too (`%5C` decodes into one), so `..\..\x` is refused there as three segments.

**Windows paths are read as paths.** `NodeUrl.init` takes `C:\x` or `C:/x` as a drive
path, spelled as `initPath` would spell it — it once parsed as scheme `C`, losing the
drive. A UNC path (`\\server\share\f`) puts its server in the authority
(`file://server/share/f`, `writePathUrlOn`), and the file backend rebuilds `\\server\…`
on Windows from any authority but `localhost` (`windows.Platform.filesystemPath`);
elsewhere a `file://` host is ignored, as before. A disk walk spells its URLs through the same `writeSegments`, so
on Windows they match `initPath`'s. Each rule takes a platform parameter so it is tested
on macOS — none of it has run on Windows.

**The spelling is not the whole of it — `FileBackend.requireBeneath` checks the real
path.** Every open, stat and chmod follows links, so a link inside a rooted tree once led
straight out of it. After the lexical check, every rooted `file://` and `container://`
operation resolves the deepest existing component and requires it beneath the root's own
real path; a dangling link is refused, since what it would create cannot be checked.
`remove` and `removeTree` act on a link rather than through it, so they check only its
parents (`absoluteLinkPath`/`fileLinkNode`) and an escaping link can still be deleted. A
link swapped in after the check can still race it. A `container://` move refuses a
destination carrying a different container override; one with none resolves here.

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
  is the semantics, not a workaround. `file://` holds it across an in-place `append` too,
  which reads the end and then writes at it.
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
  bracket every entry point; `zigstorage_deinit` clears the pointer then drains.
  Called from inside a completion or chunk callback it would wait for its own
  operation, so a thread-local `in_callback` makes it refuse (a warning and a no-op)
  instead. `zigstorage_memory_reset` before the first init has no `Io` to lock
  through and nothing to discard, so it returns. Swift's `activate()` reports whether
  the core started, and a node made without one throws `.invalidState`.
- **The FFI hands nodes the real process environment through a hand-declared libc block**
  (`Platform.processEnviron`): `_NSGetEnviron` on Darwin, `environ` elsewhere, nothing on
  Windows. 0.17 produces an `Environ` only from `std.process.Init`, which a library never
  sees. **This makes libc a dependency on every POSIX target**, linked in `build.zig`.
- **A call's `Options` describe that call in full.** `applyOptions` writes every field onto
  **the node's own backend** before each call, and a null field — or a null struct — takes
  the runtime default from `zigstorage_init`, so one call's override never carries
  into the next (`StorageContainerService(applicationSupport:)` writing, then
  `node.read()` reading the real container, is the case this is for). `timeout_ms` counts
  only with `has_timeout_ms` set, because zero means "no bound" and a struct carrying
  only a root must not clear a default by saying nothing; `max_body_bytes` pairs with
  `has_max_body_bytes` for the same reason. `file_root` confines `file://`.
  A session survives later calls changing them, having fixed its destination at `open`.
  Node creation applies the defaults the same way, copying: a handle outlives
  `zigstorage_deinit`, which frees the runtime's own.
- **An earlier call on the same node may still be resolving through the value being
  replaced**, so the `file://` and `container://` roots and `bundle://`'s path sit behind
  a small `std.Io.Mutex`, readers take their own copy under it, and an unchanged value is
  not swapped at all. `timeout_ms` is a plain `u64` — no 64-bit atomics on 32-bit targets.
- **Enums from C arrive as `c_int` and are checked** (`std.enums.fromInt`): an exhaustive
  Zig enum holding a value it does not name is undefined behaviour. `LogLevel` is
  `enum(c_int)` to match the header's width, which `header_test.zig` now compares.
- **A `CallContext` carries no inline buffer**: the chunk sink's 64 KiB is allocated only
  by `zigstorage_stream` (`bufferChunks`), since an inline one pushed every call
  past the allocator's largest size class into an `mmap`/`munmap` pair.
- **A node's attribute strings are swapped under `Node.attributes_lock`**, since
  overlapping operations each repopulate them — two replacements once freed one value
  twice. An unchanged value keeps its string, so a borrow survives a refetch; the library
  itself copies (`contentTypeCopy`) wherever it holds one across I/O.
- **`zigstorage_move` is the only entry point taking two handles**; both must stay
  valid until completion, one `Options` governs both, and the landing address comes back
  as text in `Result.bytes`.
- **Identity and address components cross the boundary; Swift rebuilds none of them** —
  comparing a Foundation `URL` would drift from the core the moment canonicalisation
  changed. Each accessor returns a pointer borrowed until the node is freed; the port
  and query come back through `zigstorage_node_port`/`_query` too.
- **A Swift service carries its `options` to every operation**, and every operation lives
  once in a `StorageServiceProtocol` extension over the `options` requirement — the five
  services are a scheme, an `options` and an initialiser each, since their bodies were
  identical. `list()` runs on the core's pool through `zigstorage_list`, which
  answers with newline-separated addresses (none can hold a newline), so it never
  blocks the cooperative pool; `openFile` stays synchronous, one open. `StorageNode`'s own
  methods carry none, so they run under the defaults, and a node a service hands back is
  used through that service again to stay under it. `StorageJSONFormat` takes an
  optional `using:` service.
- **Every Zig capability is exported**, even where C cannot express its shape: the format
  layer crosses as JSON documents rather than typed values, best-effort as in Zig. The
  wrapper is a passthrough or it is a second implementation; there is no third option.
  **The exceptions add no operation, only a Zig shape: `NodeReader`** (`Node.reader`),
  **`NodePinnedReader`** (`Node.pinnedReader`), **`NodeWriter`** (`Node.writer`),
  and the session compositions `streamFrom` and `replaceWith` — their C and Swift
  equivalents are the ranged read and the session already exported. **`AppGroup` is
  the one Zig-only answer**: a C or Swift host on Apple has Foundation already, and
  `FileManager.containerURL(forSecurityApplicationGroupIdentifier:)` is one line there,
  so an export would wrap Foundation for a caller holding it. **`Progress` (`Node.progress`) is not yet
  exported** (see "Not yet implemented"); it is meant to be, not an exception.
- `include/zigstorage.h` is hand-written and kept honest by `src/header_test.zig`,
  which `@cImport`s it and compares enums, sizes, alignments and offsets. **Update both
  together.**
- `src/module.zig` has a `comptime { _ = ffi; }` block. **Do not remove it** — without it
  the exports are never analysed and the shipped library has no symbols.
- `src/module.zig` also declares **`std_options` with `Logger.logFn`**, because `std.log`
  reads it from the root module and the static library's root is that barrel. Without it
  every diagnostic goes to the host's stderr and the C log callback never fires; only the
  Swift suite can see the difference, since a Zig test binary is its own root.

### Streaming and the format layer

- `streamTo` is exported and Swift's `stream()` uses it, so a streamed read holds one
  file handle for the whole transfer — or, on `memory://`, copies the range under the
  read lock and writes it after — and can never straddle a commit. `memory://` once wrote
  under the lock, which deadlocked a `NodeWriter` sink on another `memory://` node.
  **Do not reintroduce chunking built from repeated ranged reads** — a rename between two
  of them splices old contents onto new. `NodeReader` *is* repeated ranged reads, kept for
  consumers that must pull (a decompressor, one entry of an archive); it says so, and
  `stream()` must never be built on it. It implements `readVec` beside `stream`, reading
  the caller's bytes and the buffer's room in one ranged read (`writableVector`, as
  `std.Io.File.Reader` does): std's default `readVec` never moves a full buffer back, so
  without it every small read after the first fill was a ranged read of its own — a
  file opened per 8-byte header, 12 MB/s against 3.4 GB/s over 200-byte records.
  `NodePinnedReader` (`Node.pinnedReader`) stays open until its `deinit`, on every
  backend: where `openFile` gives a file it holds that one handle and fills by positional
  reads straight into the caller's bytes (as fast as `std.Io.File.Reader`: 15 GB/s
  against `NodeReader`'s 3.4 there), seeking without reopening, and reads the file it
  opened throughout (a commit's rename does not reach it, in-place appends do, and its
  end is never cached, so a file still growing reads on); where `openFile` is
  `Unsupported` it fills by ranged reads. Checked on Windows 11 as well: a commit over
  the file it holds and a delete of it both succeed while it reads. It is built on positional
  reads rather than wrapping `std.Io.File.Reader`, whose `discard` trusts a size cached at
  the first end of file and would stop short on a file that has grown since.
- **That isolation is against a commit, not against every writer.** On disk the transfer
  holds one descriptor, but `write`/`append`/`truncate` from another node reach the same
  inode and can land partway through.
- `streamFrom` drains a `std.Io.Reader` into a session a page at a time, **composed from
  `open`/`append`/`save` rather than dispatched to a backend** — a backend-level version
  would hold `memory://`'s process-wide lock for the whole transfer. Writing across C is
  the session in full, and **the three calls must be chained**, each submitted from the
  previous completion, since submissions run concurrently.
- `replaceWith(parts)` is the whole-body write both format layers make, a session over
  the concatenated parts (so a terminator costs no copy), composed like `streamFrom` and
  not exported for the same reason: across C it is the session in full.
- **`NodeWriter` is the push half `streamFrom` is not**: a session behind `std.Io.Writer`
  (`init` opens, each drain `append`s, `finish` saves, `deinit` without `finish` closes),
  so one node streams into another as `source.streamTo(&into.interface, .all)` — one
  `GET` for `http://`, never ranged reads. Atomic as every session is: a failed download
  into a file leaves the file as it was. Once a write fails the writer stays failed and
  `finish` returns that error, since what was staged has a hole in it.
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
  permission failure drops every sibling key. Running out of memory while parsing is
  "could not be read" too, and a repeated key is not corrupt — the last wins, as in
  Swift. A typed read ignores fields it does not know, as `JSONDecoder` does, so a value
  a newer build wrote is not read as absent and overwritten with defaults. Swift's `StorageJSONFormat` is a translator over the C entries, not a second
  implementation.
- `ZonFormat` is this port's own addition (`Format.zon`), Zig-only (no C entry, no Swift
  counterpart): `JsonFormat`'s eight entries and rules over ZON (`std.zon`), returning
  `ZonFormat.Parsed(T)` in place of `std.json.Parsed(T)`. A typed read fills missing
  fields from their defaults. ZON has no dynamic tree, so `setKey` carries each sibling
  field's text over verbatim and sorts the top-level fields by name; a typed `save` keeps
  declaration order; the `*Data` entries validate ZON text rather than normalising it.
  Output is Zig's style (four spaces, final newline). A partial write drops comments.
  **A partial write must never leave a document the next one would reset**, since that
  drops every sibling: each value is spliced first token to last (a trailing `//` once
  swallowed the comma after it), a multiline string's comma goes on its own line (it
  once became string content), a key ZON cannot spell (empty, or holding NUL) is refused,
  and the merged document is parsed back before it is written. Every entry validates
  through one parse (`ZonDocument`, escapes included); a duplicated field is invalid ZON,
  so it resets rather than reading last-wins as JSON does.

### Documentation and style

Follow `../styleguide/ZIGSTYLE.md` (the shared sibling checkout at `../styleguide`, its own repo —
never edit it from here); read `ZIGMIGRATE.md` before using any `std` API not
verified against 0.17.1, and never leave a deprecation warning behind. Swift follows
`SWIFTSTYLE.md`; SwiftLint runs `--strict` with zero violations and its rules are never
disabled — fix the code.

- Every function carries a `///` doc stating **what it does, not how**, and documents
  every parameter; a type's doc is where its design rationale goes. Mechanism belongs in
  a `//` comment beside the code.
- **Every named struct opens with `const Self = @This();`** — supporting records, test
  workers and C-layout `extern struct`s included — **and `Self` is the only alias.** A
  name for an existing type (`const Ref = *anyopaque`) is spelled out instead. A
  function-pointer type (`Completion`, `Chunk`, `LogCallback`) is a type of its own,
  not an alias, and keeps its name.
- **A struct nested in another may declare `Self` but never reference it** — Zig
  rejects the reference as ambiguous — so a supporting type with methods sits at file
  level above the primary struct (ZIGSTYLE B.2.a). `BackendConformance`'s case type `Context` is there for that reason.
- **A URL path and a filesystem path take different splitters.** `node.path()` always
  uses `/`, so split it with `std.Io.Dir.path.basenamePosix`; a path from `absolutePath` takes
  the platform-aware `dirname`. Both appear within a few lines of each other in
  `FileBackend.move`.

## Project-state heads-ups

- **`created` is null for `file://`.** The platform stat carries no creation time.
- **A Windows commit is atomic only on NTFS** (Windows 10 1607 on), as is a move onto an
  existing destination: 0.17's rename replaces with `POSIX_SEMANTICS`, so
  `windows.Platform.replace` no longer unlinks first. FAT32/exFAT fall back to a plain
  `REPLACE_IF_EXISTS` with no atomicity promised. Read from std, never run on Windows.
- **A move does not always change `file://`'s etag.** It is `"{size}-{modified}"` with
  `modified` in whole **seconds**, so a rename changing neither leaves it identical —
  which is most moves, though the mtime touch is applied regardless. Sub-second precision
  would fix it and change every etag on that backend, so it is deliberately not done.
- **On Darwin, syncing is `fsync(2)`, not `F_FULLFSYNC`** — survives a crash, not power
  loss. `std.Io` exposes no `fcntl`.
- **CoreFoundation and libc bindings are hand-declared**, and only in the platform
  folders: one `CoreFoundation` set in `src/macos`, `ObjectiveC` (the runtime's calls,
  looked up with `dlsym`, `objc_msgSend` cast per call), `_NSGetEnviron`/`statfs` beside it,
  `environ` in `src/linux` (bound by `@extern`, since a parameter there shares the name).
  Nothing cross-checks the signatures at compile time, so a wrong one is a runtime crash
  rather than a build failure. Keep the declared set minimal; release every
  `Create`/`Copy` result once.
- **`move`'s cross-device fallback cannot be reached from a unit test** — it needs a second
  mounted filesystem. A targeted test calls `copyAcrossDevices` directly, so only the
  `EXDEV` routing into it is unasserted.
- **`web/` serves each connection in a task of its own** (an unawaited `std.Io.Group`,
  whose tasks free themselves on `std.Io.Threaded`). One at a time, an idle keep-alive
  socket or a browser's speculative preconnect held the only slot. The disk gate is
  atomic for that reason. Keys under `/api/store/` are decoded like disk keys, a body
  past the limit is `413` rather than a dropped connection, and a store value that is
  not JSON is `400`.
- **`web/`'s `Request.head` slices die when the body is read.** `readerExpectContinue`
  reuses the buffer, so a route's key and content type must be copied before draining.
  Getting this wrong produced a garbage key surfacing as `OutOfMemory`, not a crash.
- **`zlint` only lints files tracked in a git repo** — outside one it reports "0 files"
  and exits 0, a silent pass. Three conflicts are resolved in-tree: `unused-decls` rejects
  the scoped logger where a file never logs (omitted) and the `std` import in
  `src/backend.zig` (which opens on `module.zig`), and `case-convention` rejects the C
  ABI's snake_case exports (`src/ffi.zig` disables it file-wide).
- **`_ = self;` on a backend operation is required, not a leftover.** Every operation
  dispatches with `inline else`, so every variant's method takes the same shape whether or
  not it reads the instance. Do not "fix" them, and do not dispatch a new operation with
  an `else =>` arm — that is how a scheme slips past it.
- **Two deliberate ZIGSTYLE deviations.** `init`/`deinit` emit no `@src()` entry trace;
  diagnostics stay on the failure path. And the process-wide allocators — the FFI
  runtime's, `memory://`'s store and the HTTP clients' — are `std.heap.smp_allocator`,
  not the `std.heap.SafeAllocator` D.2.b names: that is a debug allocator, footing every
  allocation with a checksum and stack traces and filling small buckets without reusing
  slots, and these live as long as a host app that never tears them down. Tests keep
  `std.testing.allocator`.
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
  `Node.resolve`; zigwui serves its assets through a node rooted with
  `FileBackend.setRoot`. A change to any of them is a change to those repos: build them
  (`zigagent`'s `make validate` builds every harness).

## Not yet implemented

- **`create_mode` across C and Swift**: a `create_mode`/`has_create_mode` pair in
  `zigstorage_options`, applied by `applyOptions` like `timeout_ms`; header,
  `header_test.zig` and the wrapper move together.
- **`openExclusive` across C and Swift**, and on `memory://` (a per-key lock in the
  store) and `http://` (a conditional `PUT` with `If-Match`). Zig-only and on-disk only so
  far; across C it is the session already exported, opened with an `exclusive` flag.
- **`createLink`/`readLink` across C and Swift, and in `container://`** (where a target
  would have to stay confined). Zig-only and `file://`-only so far.
- **`removeTemps` across C and Swift.** Zig-only so far; it needs an
  `zigstorage_remove_temps` entry, the header, `header_test.zig`, and the wrapper.
- **`Progress` across C and Swift.** Zig-only so far: the plan is a pointer to two
  `uint64_t` counters in `zigstorage_options`, applied by `applyOptions` like
  `timeout_ms`, and Foundation's `Progress` on the Swift side. Header, `header_test.zig`
  and the wrapper move together.
- **A cross-device *directory* move** reports `Unsupported`. `removeTree` now exists, but
  the copy-then-remove fallback for a directory has not been built on it.
- **Proxies.** `std.http.Client` would honour `http_proxy`/`https_proxy` nearly free, but
  nothing hands `HttpBackend` an environment — the network backends take only an
  allocator. Supporting them means threading the environment into the client. Until then,
  **on a network requiring a proxy every `http://` operation fails at connect**, mapping to
  `Transient` and inviting a retry that cannot succeed.
- Compare-and-swap (beyond `openExclusive`'s lock), an S3 backend, and every serialization
  format except JSON (and this port's own ZON) — deferred in the Swift package and deferred here.
- **Nothing is installed or distributed.** No committed `.a`, no `.binaryTarget`; every
  artifact stays under the build directory, `CZigStorage.xcframework` included — it is
  built for a consumer to take, not published. Revisit when an external consumer exists.
