# Porting from the Swift `InferiseStorage` SPM

This package replaces the pure-Swift SPM at `../swiftstorage` (`packageVersion`
1.0.3). The module name, the product name, and the shape of the API are
unchanged: `StorageNode` is still the whole surface, the four services still
exist, and `StorageServiceProtocol` still fronts them. Most call sites compile
untouched.

What follows is only what differs.

---

## 1. Setup

The Swift wrapper now sits on a Zig core reached through a C library, so the
package no longer builds with `swift build` alone.

|           | Old                  | New                                                             |
| --------- | -------------------- | --------------------------------------------------------------- |
| Targets   | one Swift target     | Swift target + `CInferiseStorage` system library                |
| Build     | `swift build`        | `make build` — `swift build` cannot find the archive on its own |
| Platforms | macOS 26, **iOS 26** | macOS 26 only                                                   |

`swift build` resolves the static library through a pkg-config descriptor that
`zig build` writes into `zig-out/lib/pkgconfig`; the Makefile is what sets
`PKG_CONFIG_PATH`. Nothing is installed outside the build directory.

**iOS is not currently supported.** If you ship to iOS, stop here — that gap has
to close before this package can replace the SPM for your target.

No runtime setup is required: `StorageNode.init` activates the core. Call
`StorageRuntimeService.shutDown()` only if you want to tear the worker pool down
deliberately.

---

## 2. Renames

| Old                               | New                                |
| --------------------------------- | ---------------------------------- |
| `node.create(data:)`              | `node.replace(data:)`              |
| `node.create(stream:)`            | `node.replace(stream:)`            |
| `service.create(_:data:replace:)` | `service.open` → `append` → `save` |
| `StorageNode.version`             | _removed — see §6_                 |

## 3. Signatures that lost `async` / `throws`

Both became non-throwing and synchronous. Existing `try await` call sites keep
compiling — Swift downgrades a redundant `try`/`await` to a warning — so this is
cleanup, not a blocker.

```swift
// old
let bytes = try await node.stream(offset: 0, length: 100)
for try await page in try node.enumerate() { … }

// new
let bytes = node.stream(offset: 0, length: 100)
for try await page in node.enumerate() { … }
```

## 4. `create` becomes a session

`create(data:replace:)` bundled two separate things — supplying a whole body, and
replacing atomically. They are now split.

```swift
// old
try await node.create(data: body)

// new — same thing, one call
try await node.replace(data: body)

// new — build the body incrementally; nothing is visible until save()
try await node.open()
try await node.append(data: head)
try await node.append(data: tail)
try await node.save()          // commits atomically; close() discards instead
```

`replace(stream:)` appends each chunk as it arrives rather than draining the
stream into `Data` first, so a body larger than memory now works.

**`replace:` is gone, and with it `.alreadyExists` on write.** A replacement is
unconditional. The old guard could never be race-free — another writer can win
between the check and the write — so the decision moved to the caller:

```swift
// old
try await node.create(data: body, replace: false)   // threw .alreadyExists

// new
guard try await node.exists() == false else { throw MyError.conflict }
try await node.replace(data: body)
```

## 5. Errors carry no payload

Every case is now plain. The enum is still `Equatable` and `Sendable`.

```swift
// old
catch .notFound(let node)            { … }
catch .invalidURL(let url, let why)  { … }
catch .unsupported(let op, let end)  { … }

// new
catch .notFound                      { … }
catch .invalidURL                    { … }
catch .unsupported                   { … }
```

Bindings were only ever read for logging. The node you called is already in
hand at the catch site; the `reason`/`code` strings are now diagnostics on the
Zig side, reachable through the log callback.

Three cases are new: **`.outOfMemory`**, **`.invalidState`** (an operation that
needs a session, or one that cannot run during one), and **`.notDurable`** — a
write that landed but may not survive a crash. `.notDurable` is deliberately off
the transient/permanent retry axis: retrying an `append` that already landed
appends twice.

## 6. Removed

| Removed                                                         | Why / what to do                                                     |
| --------------------------------------------------------------- | -------------------------------------------------------------------- |
| `StorageNode.version`                                           | Never populated by any backend. Drop the reference.                  |
| `StorageFormat.binary`, `.plist`, `.text`, `.sqlite`, `.duckdb` | Only `.json` was ever implemented. `StorageFormat` now has one case. |
| `RWLock` (`StorageLocks.swift`)                                 | Internal; locking lives in the Zig core.                             |

---

## 7. Behaviour changes that compile clean

These are the ones to actually watch for — none of them produce a diagnostic.

### Identity folds two spellings of one address

`StorageNode` no longer compares Foundation URLs — `==` and `hash(into:)` forward
to the core, and the core canonicalises. So an escape and the character it stands
for name the same node, where the old package treated them as different keys.

```swift
let a = try StorageNode(URL(string: "memory:///a b.json")!)
let b = try StorageNode(URL(string: "memory:///a%20b.json")!)
a == b                        // old: false   new: true
Set([a, b]).count             // old: 2       new: 1
```

`node.url` is the canonical spelling and **may differ from the one you passed
in** — spaces escape, an empty authority becomes `localhost`. Use the new
`absoluteString` for display; it is decoded and deliberately _not_ something to
feed back to `StorageNode(_:)`.

```swift
let node = try StorageNode(URL(string: "memory:///raw name.txt")!)
node.url.absoluteString       // "memory://localhost/raw%20name.txt"
node.absoluteString           // "memory://localhost/raw name.txt"
```

Anything keying a dictionary or `Set` on a `StorageNode`, or persisting
`node.url.absoluteString`, should be re-checked against this.

### An unroutable scheme is no longer rejected

The old package threw `.invalidURL` on first use of a scheme no backend owned.
Scheme and host are now defaulted instead, so **a typo'd scheme addresses the
filesystem**:

```swift
let node = try StorageNode(URL(string: "s3://bucket/key")!)
node.scheme                   // old: "s3", threw on use    new: "file"
try await node.exists()       // old: threw .invalidURL     new: checks /key
```

If you relied on that rejection to catch bad input, validate the scheme yourself
before constructing.

### `host` is no longer optional

`node.host` was `String?` and is now `String`, defaulting to `localhost`. Any
`if let` or `== nil` check against it needs updating — the compiler will point at
each one.

### `updateKey` no longer resets a document it could not read

The SPM's `readObject` returned an empty object on **any** read failure, not just
an absent asset. So a partial write against a file that existed but could not be
read — a permission failure, say — wrote only the new key and **silently dropped
every sibling key**, which is the one thing partial writes exist to protect.

The core keeps the two apart, and the wrapper now forwards to it:

```swift
// file exists, is unreadable, but its directory is writable
await StorageJSONFormat.updateKey(value, forKey: "viewer", in: node)
//   old: true  — document reset to just {"viewer": …}, "editor" gone
//   new: false — document untouched, "editor" intact
```

An absent or non-object asset still resets, as before. Only "could not be read"
changed. Code that treated `updateKey`'s `false` as impossible should now handle
it — it means the write was refused, not that it partially applied.

### `container://` addresses lost their base-directory token

The URL no longer names a directory. The container is derived — per-user data
directory plus the application identifier (the main bundle's, falling back to the
executable name).

```swift
// old
URL(string: "container:///Application%20Support/settings.json")
//   -> ~/Library/Application Support/settings.json

// new
URL(string: "container:///settings.json")
//   -> ~/Library/Application Support/<bundle id>/settings.json
//   -> ~/Library/Containers/<bundle id>/Data/Library/Application Support/<bundle id>/settings.json
//      when sandboxed
```

`Application Support` is no longer reserved — an old address still resolves, just
to a literal nested directory of that name, so **data written under the old
layout is not found at the old address.** Migrate stored URLs, and move existing
files if you have any.

Any other first component used to throw `.invalidURL`; it is now an ordinary
subdirectory. The host rule is unchanged: empty or `localhost`, anything else
rejected.

`StorageContainerService(applicationSupport:)` still exists and now replaces the
whole container directory, identifier included.

### Writes are not durable until `save()`

`write`, `append`, and `truncate` land but are not flushed. `save()` with no
session open is a plain durability barrier, so several mutations can be batched
behind one device round trip. `memory://` and `bundle://` succeed without acting.

The old package had no equivalent; `create` used `.atomic` and everything else
was unflushed. If you need the bytes to survive a crash, add a `save()`.

### `created` is always nil for `file://`

The platform stat the Zig core uses carries no creation time. `modified` is fully
populated. The old package read `.creationDateKey` and returned a real value.

### A streamed read is isolated against a commit, not against every writer

`stream()` cannot observe a session commit half-applied. On disk it is _not_
isolated from `write`/`append`/`truncate` issued through another node — those can
land partway through a transfer. `memory://` streams under the store's read lock
and is fully isolated.

`stream()` buffers `.unbounded`, so a consumer slower than the backend
accumulates the difference in memory.

### Some addresses that resolved before are now rejected

The core refuses the URL components it cannot represent, rather than dropping
them. Each of these used to succeed with the component silently discarded, which
meant two spellings named one asset while reading as two different nodes.

```swift
try StorageNode(URL(string: "file:///tmp/a?b=1")!)        // was /tmp/a — now .invalidURL
try StorageNode(URL(string: "memory:///a#b.json")!)       // was a       — now .invalidURL
try StorageNode(URL(string: "file://user@host/tmp/a")!)   // was host    — now .invalidURL
try StorageNode(URL(string: "https://u:p@example.com/a")!) //            — now .invalidURL
```

- **Userinfo and fragments** are refused on every scheme. Neither is ever sent to
  a server, and a silently dropped credential surfaces later as a `401` you
  cannot explain.
- **A port or query on a local scheme** (`file`, `memory`, `container`,
  `bundle`) is refused, because those resolve through the path and cannot see
  either.
- **A port and query on `http`/`https` are kept**, and are part of the identity.
  No default port is synthesised, so `https://h/a` and `https://h:443/a` are two
  nodes. The query is transmitted exactly as written, never re-encoded.

If you build addresses by string concatenation, this is the change most likely to
bite. A percent-escaped delimiter is unaffected — `memory:///a%23b.json` still
names a key containing a literal `#`.

---

## 8. New: `http://` and `https://`

The SPM had four backends; this package has five. `StorageHttpService` reaches a
remote endpoint through the same `StorageServiceProtocol` as the rest, so nothing
about the calling shape changes — but a remote endpoint is not a filesystem, and
three things behave differently:

- **`enumerate` reports `.unsupported`.** HTTP has no listing verb.
- **`truncate` works only to zero.** Any other length has no verb to become.
- **A session is the atomic write.** `open` stages locally, `append` builds the
  body, and `save` sends it as one `PUT` — so `close` is guaranteed not to touch
  the asset, and the body is held in memory until the commit.

```swift
let node = try StorageNode(URL(string: "https://example.com/report.bin")!)
let service = StorageHttpService(timeout: .seconds(30))
let bytes = try await service.read(node)
```

Two more differences worth knowing: **reads follow up to three redirects** while
the mutations never do (a request carrying a body is not repeatable), and a
redirected read leaves the node's address alone — so the bytes may come from
somewhere other than `node.url`. And **a trailing slash is an ordinary address
here**: `isDirectory` still reports true, but the byte operations work, because a
remote endpoint has no directories to refuse them for.

**Set a timeout.** It defaults to none, so a server that accepts a connection and
then stalls will block the call indefinitely. The bound covers the whole exchange
and applies per request, so a session's `open` and `save` each get the full
duration.

**Proxies are not supported**: `http_proxy` and `https_proxy` are ignored, so on
a network that requires one every request fails at connect.

---

## 9. Unchanged

`packageVersion` keeps its name and its type. It is no longer a literal — the
value crosses from the Zig core, which reads it from `build.zig.zon`, so nothing
can drift. `StorageRuntimeService.version` returns the same string.

**`memory://` is shared again.** The SPM's `StorageMemoryService.shared` held one
process-wide store, and so does this package: two `StorageNode`s at one
`memory://` URL see each other's assets, and an asset outlives the node that
wrote it. No porting work — it is called out because an earlier revision of this
package isolated the store per node, and that divergence is now gone.

`StorageMemoryService.reset()` is new, and is **for tests only**. It empties the
shared store for the whole process, so it wipes data out from under any live node
— including in a parallel test suite, which is why this package's own Swift tests
do not call it.

`StorageScheme`, `StorageJSONFormat` (`load`/`save`/`loadKey`/`updateKey`, still
best-effort, still byte-stable sorted-key output), the attribute properties other
than `version`/`created`, `.shared` on all four services, and every service's
per-instance injection (`StorageBundleService(bundle:)`,
`StorageContainerService(applicationSupport:)`).

`StorageServiceProtocol` gains `open`, `close`, and `save`, and drops `create`. A
custom conformance needs updating; there were none in the SPM.
