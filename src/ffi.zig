// zlint-disable case-convention
// Every `export fn` below is a C symbol, so snake_case is required by the ABI
// rather than optional style. The rule cannot tell exported names from Zig ones.

const std = @import("std");
const log = std.log.scoped(.zigstorage_ffi);
const mod = @import("module.zig");

/// The storage error set, as it crosses into C.
///
/// The one place the typed error set degrades to codes. Zero is success so a C
/// caller can branch on truthiness; every other value maps 1:1 onto a
/// `StorageError` case, which is what lets the Swift wrapper reconstruct its own
/// typed error rather than inspecting strings.
pub const ErrorCode = enum(c_int) {
    ok = 0,
    notFound = 1,
    alreadyExists = 2,
    invalidUrl = 3,
    permission = 4,
    directoryNotEmpty = 5,
    notADirectory = 6,
    unsupported = 7,
    transient = 8,
    permanent = 9,
    cancelled = 10,
    outOfMemory = 11,
    /// The library was not initialised, or a handle was null.
    invalidState = 12,
    /// An `fsync` request could not be honoured. Whether the asset changed depends
    /// on what was in flight: committing a session leaves the previous contents in
    /// place, while in-place mutations have already landed.
    notDurable = 13,
    /// A node in the operation has a session open. `move` reports this rather than
    /// waiting, because a session commit renames onto the path being moved.
    busy = 14,

    /// Maps a storage error onto the code a C caller sees.
    ///
    /// The one place the typed error set degrades to integers, so a consumer can
    /// rebuild its own typed error rather than inspecting strings.
    ///
    /// - `err`: The storage error to map.
    /// - Returns: The matching code.
    fn from(err: mod.StorageError) ErrorCode {
        return switch (err) {
            mod.StorageError.NotFound => .notFound,
            mod.StorageError.AlreadyExists => .alreadyExists,
            mod.StorageError.InvalidUrl => .invalidUrl,
            mod.StorageError.Permission => .permission,
            mod.StorageError.DirectoryNotEmpty => .directoryNotEmpty,
            mod.StorageError.NotADirectory => .notADirectory,
            mod.StorageError.Unsupported => .unsupported,
            mod.StorageError.Transient => .transient,
            mod.StorageError.Permanent => .permanent,
            mod.StorageError.Cancelled => .cancelled,
            mod.StorageError.OutOfMemory => .outOfMemory,
            mod.StorageError.NotDurable => .notDurable,
            mod.StorageError.Busy => .busy,
        };
    }
};

/// The outcome of an asynchronous operation.
///
/// One shape for every operation, so the header carries a single callback type.
/// `bytes` is populated by the operations that hand back bytes or an address, and
/// is owned by the caller from the moment the callback fires: it must be released
/// with `inferise_storage_free`.
pub const Result = extern struct {
    code: ErrorCode,
    bytes: ?[*]const u8 = null,
    length: usize = 0,
    /// The answer from a yes-or-no operation, whether a document was found, or
    /// whether `value` is known; false otherwise.
    present: bool = false,
    /// The number `inferise_storage_available_space` answered, meaningful only
    /// when `present` is true; zero for every other operation.
    ///
    /// Its own field rather than `length`, which is a `size_t` and would truncate
    /// a volume's free bytes on a 32-bit target.
    value: u64 = 0,
};

/// Invoked exactly once per submitted operation, on whichever thread ran it.
pub const Completion = *const fn (context: ?*anyopaque, result: *const Result) callconv(.c) void;

/// The configuration one call runs under, carrying the Swift façades' per-instance
/// settings.
///
/// This is how `StorageContainerService(applicationSupport:)` and
/// `StorageBundleService(bundle:)` reach the backends without a process-global
/// setter: the values travel with the call, so two service instances configured
/// differently cannot interfere. **A call's options describe it in full**: a field
/// left null — or the whole struct — takes the process default from
/// `inferise_storage_init`, so one call's override never leaks into the next.
pub const Options = extern struct {
    /// Replaces the resolved container directory for `container://`, in full.
    container_root: ?[*:0]const u8 = null,
    /// Replaces the default bundle for `bundle://`.
    bundle_path: ?[*:0]const u8 = null,
    /// How long one `http://` or `https://` request may take, in milliseconds,
    /// when `has_timeout_ms` is set; zero then means no bound.
    ///
    /// **Per request, not per session**: a session is several calls across this
    /// surface, each its own submission, so an `open` and a `save` under a
    /// five-second timeout get five seconds each rather than five between them.
    /// Ignored by every other scheme, which has no request to bound.
    timeout_ms: u64 = 0,
    /// Whether `timeout_ms` says anything for this call, rather than leaving the
    /// process default. Read only per call: `inferise_storage_init` takes
    /// `timeout_ms` as the default either way.
    has_timeout_ms: bool = false,
    /// Confines `file://` beneath this directory: every address resolves under it,
    /// and one that climbs out — by `..` or through a link — is `invalidUrl`.
    file_root: ?[*:0]const u8 = null,
    /// The most bytes an `http://` or `https://` response body may decode to, when
    /// `has_max_body_bytes` is set; zero then means no cap. Counted after
    /// decompression, so it bounds a compressed body's expansion too. A body past it
    /// is `permanent`.
    max_body_bytes: u64 = 0,
    /// Whether `max_body_bytes` says anything for this call, rather than leaving the
    /// process default. Read only per call, as `has_timeout_ms` is.
    has_max_body_bytes: bool = false,
};

/// A node's attributes, flattened for C.
///
/// The string fields borrow from the node and stay valid until it is freed or its
/// attributes are refetched. `has_*` flags stand in for Zig's optionals.
pub const Attributes = extern struct {
    size: u64 = 0,
    has_size: bool = false,
    created: i64 = 0,
    has_created: bool = false,
    modified: i64 = 0,
    has_modified: bool = false,
    content_type: ?[*:0]const u8 = null,
    etag: ?[*:0]const u8 = null,
    owner: ?[*:0]const u8 = null,
};

/// What a raw file handle is opened for, as it crosses into C.
///
/// Mirrors `OpenFileMode` value for value; `inferise_storage_open_mode` in the
/// header, kept honest by `header_test.zig`.
pub const OpenMode = enum(c_int) {
    read = 0,
    write = 1,
    append = 2,

    /// The Zig mode this C mode names.
    ///
    /// - `self`: The C mode.
    /// - Returns: The matching `OpenFileMode`.
    fn mode(self: OpenMode) mod.OpenFileMode {
        return switch (self) {
            .read => .read,
            .write => .write,
            .append => .append,
        };
    }
};

/// A raw file handle as C holds it: a descriptor on POSIX, a `HANDLE` on Windows.
///
/// `inferise_storage_file` in the header. Ownership passes to the caller, who
/// closes it with the platform's own call (`close`, `CloseHandle`).
pub const FileHandle = std.Io.File.Handle;

/// Everything the library owns between `inferise_storage_init` and
/// `inferise_storage_deinit`.
///
/// The `Io` is deliberately **not**
/// `Io.Threaded.global_single_threaded`, which ZIGMIGRATE suggests for FFI
/// boundaries: that instance supports neither concurrency nor cancellation, and
/// this library's contract is thread-safe. A real threaded instance is what lets
/// `NodeAsync` dispatch concurrently instead of silently running everything
/// inline.
const Runtime = struct {
    const Self = @This();

    node_async: mod.NodeAsync,
    /// Owned copies of the process-wide defaults, if any were supplied.
    container_root: ?[]const u8 = null,
    bundle_path: ?[]const u8 = null,
    file_root: ?[]const u8 = null,
    /// The process-wide request timeout for the network schemes, in milliseconds.
    /// Zero means no bound, which is also the default.
    timeout_ms: u64 = 0,
    /// The process-wide cap on a decoded `http://` body, in bytes. Zero means no cap,
    /// which is also the default.
    max_body_bytes: u64 = 0,

    /// The `Io` every operation and every node handle runs on.
    ///
    /// Process-wide and **never torn down**, on the same terms as the allocator
    /// below. A node handle may outlive `inferise_storage_deinit`, and releasing
    /// one takes its backend's session lock — which runs through this `Io`. Shutting
    /// the worker pool down while a handle still refers to it would turn
    /// `inferise_storage_node_free` into a use-after-free, which is precisely the
    /// call that has to work unconditionally. Re-initialising the library reuses it
    /// rather than building a second pool.
    // SAFETY: started by `create` before anything reads it, under the runtime
    // guard, and `threaded_started` is what records that it has been. It cannot be
    // initialised here because `.init` needs the allocator at run time.
    var threaded: std.Io.Threaded = undefined;

    /// Whether `threaded` has been started. Read and written under the runtime
    /// guard, like `runtime` itself.
    var threaded_started: bool = false;

    /// Builds the runtime, releasing every part again if a later step fails.
    ///
    /// Split out so the cleanup can be `errdefer`red: the exported entry point
    /// returns an `ErrorCode` rather than an error union, and an `errdefer` there
    /// would never run.
    ///
    /// - `options`: Process-wide defaults, or null to take the built-in ones.
    /// - Returns: The initialised runtime; the caller owns it.
    fn create(options: ?*const Options) std.mem.Allocator.Error!*Self {
        // Named for what it is rather than `allocator`, which would shadow the
        // container-level declaration below — Zig forbids that.
        const allocation = Self.allocator();
        if (!Self.threaded_started) {
            Self.threaded = .init(allocation, .{});
            Self.threaded_started = true;
        }

        const created = try allocation.create(Self);
        errdefer allocation.destroy(created);

        created.* = .{ .node_async = .init(Self.io()) };

        if (options) |config| {
            created.container_root = try dupeOptional(allocation, config.container_root);
            errdefer if (created.container_root) |root| allocation.free(root);
            created.bundle_path = try dupeOptional(allocation, config.bundle_path);
            errdefer if (created.bundle_path) |path| allocation.free(path);
            created.file_root = try dupeOptional(allocation, config.file_root);
            created.timeout_ms = config.timeout_ms;
            created.max_body_bytes = config.max_body_bytes;
        }
        return created;
    }

    /// Hands back the allocator every library allocation comes from.
    ///
    /// Deliberately takes no receiver: the allocator outlives the runtime, so
    /// releasing a handle must never be made conditional on the runtime still
    /// being there — that would strand the handle instead of freeing it.
    ///
    /// - Returns: The process-wide, thread-safe allocator.
    fn allocator() std.mem.Allocator {
        // Thread-safe by construction, which the FFI's concurrency contract needs.
        return std.heap.smp_allocator;
    }

    /// Hands back the process environment every node is built with.
    ///
    /// **Hand-declared, because 0.16 removed every other route.** `std.process.Environ`
    /// is only produced by `std.process.Init`, which belongs to the host's `main` — and
    /// a library linked into someone else's program never sees one. Without this the
    /// FFI would hand every node an empty environment, so `container://` could not
    /// resolve its directory and a `~` address could not resolve at all: both would
    /// report `invalidUrl` from C and Swift while working from Zig.
    ///
    /// The declarations carry the same caveat as the CoreFoundation bindings: nothing
    /// cross-checks them at compile time, so a wrong one is a runtime fault rather than
    /// a build failure. Keep them minimal.
    ///
    /// Darwin resolves the block through `_NSGetEnviron` rather than the `environ`
    /// symbol, because that symbol is not reliably available to code that ends up in a
    /// shared image there. Windows needs no declaration: its block reads the process
    /// environment through the OS directly.
    ///
    /// Takes no receiver for the same reason as `allocator` and `io`: it is process
    /// state, not the runtime's, and a node outlives the runtime.
    ///
    /// - Returns: The process environment.
    fn processEnviron() std.process.Environ {
        if (mod.is_windows) return .{ .block = .global };
        const block = if (mod.is_darwin) _NSGetEnviron().* else environ;
        return .{ .block = .{ .slice = std.mem.span(block) } };
    }

    /// The POSIX environment block, as libc publishes it.
    extern "c" var environ: [*:null]?[*:0]const u8;

    /// Reads the environment block on Darwin, where the `environ` symbol is not
    /// reliably linkable and libc publishes this accessor instead.
    extern "c" fn _NSGetEnviron() *[*:null]?[*:0]const u8;

    /// Hands back the `Io` every node captures.
    ///
    /// Takes no receiver for the same reason as `allocator`: a node outlives the
    /// runtime, and so must the `Io` it was built with.
    ///
    /// - Returns: The process-wide `Io`.
    fn io() std.Io {
        return Self.threaded.io();
    }
};

/// The process-global runtime.
///
/// Guarded only for init, deinit, and the moment a call takes it; once taken, each
/// node is internally thread-safe and callers go straight to it. `std.Thread.Mutex`
/// no longer exists in 0.16 and `Io.Mutex` needs an `Io` that does not exist yet at
/// init time, so this is a plain atomic flag — held across a handful of
/// instructions, never across I/O.
var runtime: ?*Runtime = null;
var runtime_guard: std.atomic.Value(bool) = .init(false);

/// How many calls have taken the runtime and not yet let go of it.
///
/// The guard alone cannot make releasing the runtime safe: a call reads the pointer
/// and then uses it for as long as submission takes, so clearing the pointer under
/// the guard would still leave `inferise_storage_deinit` free to destroy the
/// runtime underneath a call already in progress. This count is what closes that
/// window.
var runtime_users: std.atomic.Value(usize) = .init(0);

/// Whether this thread is inside a caller's callback — a completion or a chunk.
///
/// `inferise_storage_deinit` waits for every operation in flight, and the one whose
/// callback is running is among them: called from there it would wait for itself
/// forever. This is how it notices and refuses instead.
threadlocal var in_callback: bool = false;

/// Takes the runtime guard.
///
/// A spin lock rather than a mutex field: it is held for a pointer read and
/// nothing else, so parking a thread would cost more than the wait it saves.
fn lockRuntime() void {
    while (runtime_guard.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

/// Releases the runtime guard.
///
/// Paired with `lockRuntime` at every site, which is what keeps the guard from
/// outliving the pointer read it protects.
fn unlockRuntime() void {
    runtime_guard.store(false, .release);
}

/// Takes the runtime for the duration of one call.
///
/// The result stays valid until the matching `releaseRuntime`, which is what makes
/// it safe to keep across a submission. Every taker must release exactly once.
///
/// - Returns: The runtime, or null when the library is uninitialised.
fn acquireRuntime() ?*Runtime {
    lockRuntime();
    defer unlockRuntime();
    const current = runtime orelse return null;
    _ = runtime_users.fetchAdd(1, .acquire);
    return current;
}

/// Lets go of a runtime taken by `acquireRuntime`.
///
/// Ends this call's claim on the runtime. Once the count reaches zero a pending
/// `deinit` may proceed, so this must not run until the operation is in the
/// group and `NodeAsync.deinit` can wait for it instead.
fn releaseRuntime() void {
    _ = runtime_users.fetchSub(1, .release);
}

// -----------------------------------------------------------------------------
// Lifecycle

/// Initialises the library.
///
/// Must be called before any operation is submitted, and is idempotent: a second
/// call while the library is running reports `ok` without disturbing anything, so
/// several components of one process can each initialise defensively. The options
/// are process-wide defaults that every node created afterwards starts from; a
/// per-call `Options` overrides them for one operation. The worker pool it starts is
/// never torn down, so a handle can be released after `inferise_storage_deinit`.
///
/// - `options`: Process-wide defaults, or null to take the built-in ones.
/// - Returns: `ok` on success or when already initialised, `outOfMemory` otherwise.
export fn inferise_storage_init(options: ?*const Options) ErrorCode {
    lockRuntime();
    defer unlockRuntime();
    if (runtime != null) return .ok;

    runtime = Runtime.create(options) catch return .outOfMemory;
    return .ok;
}

/// Waits for in-flight work, then releases everything the library owns.
///
/// The worker pool is deliberately left running — see `Runtime.threaded`.
export fn inferise_storage_deinit() void {
    if (in_callback) {
        log.warn("{s}:{d} :: inferise_storage_deinit called from a callback; refused, since it would wait for that callback's own operation", .{ @src().file, @src().line });
        return;
    }
    lockRuntime();
    const current = runtime orelse {
        unlockRuntime();
        return;
    };
    runtime = null;
    unlockRuntime();

    // Clearing the pointer stops anyone new taking the runtime; this waits for the
    // callers that already had. Only the submission window is covered, which is all
    // that is needed — once an operation is in the group, `node_async.deinit` is
    // what waits for it.
    while (runtime_users.load(.acquire) != 0) std.atomic.spinLoopHint();

    const allocator = Runtime.allocator();
    current.node_async.deinit();
    if (current.container_root) |root| allocator.free(root);
    if (current.bundle_path) |path| allocator.free(path);
    if (current.file_root) |root| allocator.free(root);
    allocator.destroy(current);
}

/// Reports the package version.
///
/// A static string compiled into the library, so it needs no initialisation, cannot
/// fail, and must not be freed. Its bytes stay valid for the life of the process.
///
/// - Returns: The version text, owned by the library and valid for its lifetime.
export fn inferise_storage_version() [*:0]const u8 {
    return mod.Version.c_string.ptr;
}

/// Releases bytes a completion handed out.
///
/// The only correct way to release them: they come from the library's allocator
/// rather than the host's, so `free` on the C side is undefined. Every completion
/// whose result carries non-null `bytes` hands over a buffer the caller then owns —
/// `read`, the JSON loads, `move`, `resolve` and `list` among them. Accepts null, and
/// is independent of the library's initialisation state.
///
/// - `bytes`: The buffer a completion handed out, or null to do nothing.
/// - `length`: How many bytes it holds.
export fn inferise_storage_free(bytes: ?[*]const u8, length: usize) void {
    const pointer = bytes orelse return;
    Runtime.allocator().free(@constCast(pointer[0..length]));
}

// -----------------------------------------------------------------------------
// Diagnostics

/// Installs a diagnostics callback, or restores stderr when passed null.
///
/// The message and scope are borrowed for the duration of the call only.
///
/// - `callback`: The sink diagnostics are delivered to, or null for stderr.
export fn inferise_storage_set_log_callback(callback: ?mod.LogCallback) void {
    mod.Logger.setCallback(callback);
}

/// Sets the minimum severity that reaches the callback.
///
/// Filtering here rather than in the host means a suppressed record costs nothing
/// but the comparison, since it is dropped before it is formatted. Applies process
/// wide and takes effect for records emitted after it returns; one already being
/// delivered is unaffected.
///
/// - `level`: The lowest severity that is still delivered.
export fn inferise_storage_set_log_level(level: c_int) void {
    // Taken as the raw integer: a C caller can pass any value, and an exhaustive
    // Zig enum holding one it does not name is undefined behaviour.
    const known = std.enums.fromInt(mod.LogLevel, level) orelse return;
    mod.Logger.setLevel(known);
}

// -----------------------------------------------------------------------------
// Nodes

/// Addresses `url`, handing back a node handle.
///
/// The entry point every operation starts from: a handle carries the canonicalised
/// address and the backend its scheme selected, and stays valid until it is freed.
/// The address is canonicalised rather than kept verbatim, so the text a later
/// `inferise_storage_node_url` reports may differ from what was passed in. The
/// process-wide defaults are copied onto the new node's own backend, so two handles
/// never contend over configuration. Answers null rather than a code for every
/// failure — a malformed URL, an uninitialised library, or exhausted memory.
///
/// - `url`: The URL to address, NUL-terminated.
/// - Returns: A handle the caller must free, or null when it could not be made.
export fn inferise_storage_node_create(url: ?[*:0]const u8) ?*mod.Node {
    const current = acquireRuntime() orelse return null;
    defer releaseRuntime();
    const text = url orelse return null;

    // The real process environment, read through a hand-declared libc block, so a
    // `~` address and `container://`'s derived directory resolve here exactly as
    // they do for a Zig caller. An explicit root still overrides it.
    const node = mod.Node.init(Runtime.allocator(), Runtime.io(), Runtime.processEnviron(), std.mem.span(text)) catch return null;
    return adoptHandle(current, node);
}

/// Addresses a filesystem path, handing back a `file://` node handle.
///
/// `inferise_storage_node_create` reads its argument as a URL, which is wrong for a
/// path in two ways: a `%` in a name is taken for an escape, and a relative path
/// resolves from the root. This resolves the path against the current directory
/// and escapes it, so the node names exactly the file the path does; a trailing
/// separator addresses a directory. Answers null for every failure, as
/// `inferise_storage_node_create` does.
///
/// - `path`: The filesystem path, absolute or relative, NUL-terminated.
/// - Returns: A handle the caller must free, or null when it could not be made.
export fn inferise_storage_node_create_path(path: ?[*:0]const u8) ?*mod.Node {
    const current = acquireRuntime() orelse return null;
    defer releaseRuntime();
    const text = path orelse return null;

    const node = mod.Node.initPath(Runtime.allocator(), Runtime.io(), Runtime.processEnviron(), std.mem.span(text)) catch return null;
    return adoptHandle(current, node);
}

/// Releases a node handle.
///
/// Discards any session open on it rather than committing, since a staged
/// replacement was never promised to anyone, and invalidates every string previously
/// borrowed from the handle. Null is accepted and does nothing. Deliberately
/// independent of the library's initialisation state: a handle
/// outliving `inferise_storage_deinit` must still be releasable, or it is stranded
/// for the life of the process.
///
/// - `handle`: The node to release.
export fn inferise_storage_node_free(handle: ?*mod.Node) void {
    const node = handle orelse return;
    node.deinit();
    Runtime.allocator().destroy(node);
}

/// Reports the node's canonical URL.
///
/// This is the spelling to store or hand to another process, and the one to pass back
/// to `inferise_storage_node_create`. The bytes are borrowed for the node's lifetime
/// and are not NUL-terminated, so a caller wanting a C string copies them.
///
/// - `handle`: The node whose URL is wanted.
/// - `length`: Set to the URL's byte count, or null when the caller does not want it.
/// - Returns: The URL bytes, or null when the handle is null.
export fn inferise_storage_node_url(handle: ?*mod.Node, length: ?*usize) ?[*]const u8 {
    const node = handle orelse return null;
    if (length) |out| out.* = node.urlString().len;
    return node.urlString().ptr;
}

/// Reports the node's decoded address.
///
/// For display only. Decoding is lossy for the characters that delimit a URL, so
/// this cannot be handed back to `inferise_storage_node_create` — use
/// `inferise_storage_node_url` for that.
///
/// - `handle`: The node whose address is wanted.
/// - `length`: Set to the byte count, or null when the caller does not want it.
/// - Returns: The decoded address, or null when the handle is null.
export fn inferise_storage_node_absolute_string(handle: ?*mod.Node, length: ?*usize) ?[*]const u8 {
    const node = handle orelse return null;
    const text = node.absoluteString();
    if (length) |out| out.* = text.len;
    return text.ptr;
}

/// Reports the node's scheme.
///
/// Never empty: an address naming no routable scheme is read as a `file://` one, so
/// there is always a scheme to report. Borrowed for the node's lifetime and not
/// NUL-terminated.
///
/// - `handle`: The node whose scheme is wanted.
/// - `length`: Set to the byte count, or null when the caller does not want it.
/// - Returns: The scheme text, or null when the handle is null.
export fn inferise_storage_node_scheme(handle: ?*mod.Node, length: ?*usize) ?[*]const u8 {
    const node = handle orelse return null;
    const text = node.scheme().toString();
    if (length) |out| out.* = text.len;
    return text.ptr;
}

/// Reports the node's authority.
///
/// Never empty: an address carrying no authority, or an empty one, takes the default
/// of `localhost`. Borrowed for the node's lifetime and not NUL-terminated.
///
/// - `handle`: The node whose host is wanted.
/// - `length`: Set to the byte count, or null when the caller does not want it.
/// - Returns: The host text, or null when the handle is null.
export fn inferise_storage_node_host(handle: ?*mod.Node, length: ?*usize) ?[*]const u8 {
    const node = handle orelse return null;
    const text = node.host();
    if (length) |out| out.* = text.len;
    return text.ptr;
}

/// Reports the node's key within its container.
///
/// Decoded and without a leading slash, which is the form a backend resolves
/// against. For `container://` and `bundle://` the key is relative to a root the
/// address never spells, so it is not the path the asset occupies on disk. Borrowed
/// for the node's lifetime and not NUL-terminated.
///
/// - `handle`: The node whose path is wanted.
/// - `length`: Set to the byte count, or null when the caller does not want it.
/// - Returns: The path text, or null when the handle is null.
export fn inferise_storage_node_path(handle: ?*mod.Node, length: ?*usize) ?[*]const u8 {
    const node = handle orelse return null;
    const text = node.path();
    if (length) |out| out.* = text.len;
    return text.ptr;
}

/// Reports the port the address named.
///
/// The caller's port, never a scheme default: `https://h/a` names none and
/// `https://h:443/a` names 443, and the two are different addresses. Only the network
/// schemes carry one.
///
/// - `handle`: The node whose port is wanted.
/// - `port`: Set to the port when there is one; left alone otherwise.
/// - Returns: Whether the address named a port.
export fn inferise_storage_node_port(handle: ?*mod.Node, port: ?*u16) bool {
    const node = handle orelse return false;
    const value = node.port() orelse return false;
    if (port) |out| out.* = value;
    return true;
}

/// Reports the query, without its leading `?`, exactly as it was written.
///
/// Never decoded: folding an escape would re-spell one parameter as two. The bytes
/// are borrowed for the node's lifetime and are not NUL-terminated.
///
/// - `handle`: The node whose query is wanted.
/// - `length`: Set to the query's byte count, or null when the caller does not want it.
/// - Returns: The query bytes, or null when the address carries none.
export fn inferise_storage_node_query(handle: ?*mod.Node, length: ?*usize) ?[*]const u8 {
    const node = handle orelse return null;
    const value = node.query() orelse return null;
    if (length) |out| out.* = value.len;
    return value.ptr;
}

/// Reports whether the address denotes a directory rather than an asset.
///
/// Answered from the address alone — a trailing separator is the only marker — so no
/// backend is consulted and nothing is read. Binding on the four local backends,
/// which refuse the byte operations on such an address, and advisory on `http://`,
/// where a trailing slash is an ordinary URL.
///
/// - `handle`: The node to inspect.
/// - Returns: Whether the address denotes a directory; false when the handle is null.
export fn inferise_storage_node_is_directory(handle: ?*mod.Node) bool {
    const node = handle orelse return false;
    return node.isDirectory();
}

/// Reports the content type the address implies.
///
/// Read from the path's extension alone, so it says nothing about what is actually
/// stored, and an unrecognised extension implies `application/octet-stream` rather
/// than nothing. Borrowed for the node's lifetime and not NUL-terminated.
///
/// - `handle`: The node to inspect.
/// - `length`: Set to the byte count, or null when the caller does not want it.
/// - Returns: The inferred type, or null when the handle is null.
export fn inferise_storage_node_inferred_content_type(handle: ?*mod.Node, length: ?*usize) ?[*]const u8 {
    const node = handle orelse return null;
    const text = node.inferredContentType();
    if (length) |out| out.* = text.len;
    return text.ptr;
}

/// Reports whether two handles address the same asset.
///
/// The comparison is the library's, not the caller's: two spellings of one
/// address are equal here even though their texts differ.
///
/// - `left`: The first address.
/// - `right`: The second address.
/// - Returns: Whether both name the same asset; false when either handle is null.
export fn inferise_storage_node_equals(left: ?*mod.Node, right: ?*mod.Node) bool {
    const first = left orelse return false;
    const second = right orelse return false;
    return first.eql(second);
}

/// Hashes the node's address.
///
/// Agrees with `inferise_storage_node_equals`, so a host keying a table on this never
/// sees one asset as two entries, and is stable for the handle's whole life. Not a
/// cryptographic hash, and not stable across builds.
///
/// - `handle`: The node to hash.
/// - Returns: The hash, or zero when the handle is null.
export fn inferise_storage_node_hash(handle: ?*mod.Node) u64 {
    const node = handle orelse return 0;
    return node.hash();
}

/// Discards every asset held by the process-wide `memory://` store.
///
/// **For tests**, so a suite can start from a known state; nothing in ordinary
/// use needs it. Does not touch sessions staged on live nodes, so a node with one
/// open will revive its key when it commits — call this with no live nodes.
///
/// Independent of the library's initialisation state, like the other handle-free
/// entry points.
export fn inferise_storage_memory_reset() void {
    // Before the first init there is no `Io` to take the store's lock through —
    // and nothing the C surface could have stored to discard.
    lockRuntime();
    const started = Runtime.threaded_started;
    unlockRuntime();
    if (!started) return;
    mod.MemoryBackend.reset(Runtime.io());
}

// -----------------------------------------------------------------------------
// The JSON format layer
//
// Documents rather than typed values: the Zig entries are generic over a Zig
// type, which has no C spelling. A caller encodes its own values — Foundation's
// `Codable`, on the Swift side — and this surface owns every rule above that:
// sorted-key output, best-effort reads, and `set_key`'s refusal to write a
// document it could not read. Reimplementing those in the consumer is what this
// exists to stop.
//
// **Best-effort, unlike every other entry point here.** A missing, corrupt, or
// unreadable document completes `ok` with a null `bytes` pointer rather than an
// error code, so a caller substitutes its own default instead of branching on
// failure.

/// Reads the whole document.
///
/// Best-effort, unlike the byte operations: an absent, corrupt, or unreadable
/// document completes `ok` with a null `bytes` pointer rather than an error, so a
/// caller substitutes its own default instead of branching on failure. Nothing is
/// written, so collapsing a read failure into a miss costs nothing.
///
/// - `handle`: The node the operation runs against.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked once; a non-null `bytes` must be freed by the caller.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_json_load(handle: ?*mod.Node, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    call.submit(mod.JsonFormat.loadData, .{}, Bridge.optionalBytes);
    return .ok;
}

/// Stores `json` as the whole document, atomically.
///
/// The text is normalised before it lands, so a document written here is
/// byte-identical to one the Zig entries wrote, whatever encoder produced it.
///
/// - `handle`: The node the operation runs against.
/// - `json`: The document to store; needs only to survive this call.
/// - `length`: Byte count of `json`.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once; `present` reports whether it was stored.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_json_save(handle: ?*mod.Node, json: ?[*]const u8, length: usize, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const data = json orelse return .invalidState;
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    const payload = call.context.adopt(data[0..length]) orelse {
        call.abandon();
        return .outOfMemory;
    };
    call.submit(mod.JsonFormat.saveData, .{payload}, Bridge.boolean);
    return .ok;
}

/// Reads one top-level key's value.
///
/// The read half of letting several stores share one document, each owning one
/// top-level key. Best-effort like `inferise_storage_json_load`: an absent asset, a
/// document that is not an object, and an absent key all complete `ok` with a null
/// `bytes` pointer.
///
/// - `handle`: The node the operation runs against.
/// - `key`: The top-level key to read; needs only to survive this call.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked once; a non-null `bytes` must be freed by the caller.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_json_get_key(handle: ?*mod.Node, key: ?[*:0]const u8, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const name = key orelse return .invalidState;
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    const owned = call.context.adoptKey(std.mem.span(name)) orelse {
        call.abandon();
        return .outOfMemory;
    };
    call.submit(mod.JsonFormat.getKeyData, .{owned}, Bridge.optionalBytes);
    return .ok;
}

/// Merges `json` in under `key`, leaving every sibling key untouched.
///
/// Refuses to write when the document could not be read: an absent or non-object
/// asset resets, while a permission or resource failure reports `present` false
/// and leaves the asset alone. Collapsing the two would drop every sibling on a
/// failure that says nothing about them.
///
/// - `handle`: The node the operation runs against.
/// - `key`: The top-level key to write; needs only to survive this call.
/// - `json`: The key's new value; needs only to survive this call.
/// - `length`: Byte count of `json`.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once; `present` reports whether it was written.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_json_set_key(handle: ?*mod.Node, key: ?[*:0]const u8, json: ?[*]const u8, length: usize, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const name = key orelse return .invalidState;
    const data = json orelse return .invalidState;
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    const owned_key = call.context.adoptKey(std.mem.span(name)) orelse {
        call.abandon();
        return .outOfMemory;
    };
    const payload = call.context.adopt(data[0..length]) orelse {
        call.abandon();
        return .outOfMemory;
    };
    call.submit(mod.JsonFormat.setKeyData, .{ owned_key, payload }, Bridge.boolean);
    return .ok;
}

/// Copies the node's currently-known attributes into `out`.
///
/// Synchronous and reads nothing: it reports the snapshot the last
/// `inferise_storage_fetch_attributes` or walk left on the node, so a caller wanting
/// current values fetches first. Anything the node does not know is reported through
/// the matching `has_` flag rather than a sentinel, and a string field is null when
/// unset. The strings are borrowed for the node's lifetime.
///
/// - `handle`: The node whose attributes are wanted.
/// - `out`: Where the attributes are written.
/// - Returns: `ok`, or `invalidState` when either argument is null.
export fn inferise_storage_node_attributes(handle: ?*mod.Node, out: ?*Attributes) ErrorCode {
    const node = handle orelse return .invalidState;
    const attributes = out orelse return .invalidState;

    attributes.* = .{};
    if (node.size) |value| {
        attributes.size = value;
        attributes.has_size = true;
    }
    if (node.created) |value| {
        attributes.created = value;
        attributes.has_created = true;
    }
    if (node.modified) |value| {
        attributes.modified = value;
        attributes.has_modified = true;
    }
    // Attribute strings are stored as slices; expose them only when they happen to
    // be NUL-terminable without copying, which the setters guarantee by allocating
    // through the same allocator that owns the node. Read under the node's lock, so
    // an operation populating them concurrently cannot be caught mid-swap.
    node.attributes_lock.lockUncancelable(node.io);
    defer node.attributes_lock.unlock(node.io);
    attributes.content_type = terminated(node.content_type);
    attributes.etag = terminated(node.etag);
    attributes.owner = terminated(node.owner);
    return .ok;
}

// -----------------------------------------------------------------------------
// Asynchronous operations
//
// Each submits and returns immediately; the callback fires exactly once. When the
// `Io` implementation cannot spawn, the operation runs inline and the callback
// fires before submission returns — legal, and the documented fallback.
//
// The node, any byte buffer, and the context must all stay valid until the
// callback runs.

/// Reads an asset, delivering its bytes to the completion.
///
/// The completion's buffer is owned by the caller and must be released with
/// `inferise_storage_free`; nothing else can free it correctly. A range running past
/// the end delivers what is there, and one starting past it delivers no bytes rather
/// than failing. Reports `notFound` when nothing is stored, which is what keeps
/// absent distinguishable from empty. While a session is open on the node this still
/// reads the previously committed contents.
///
/// - `handle`: The node the operation runs against.
/// - `request`: The byte range to read, and any per-call overrides.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_read(handle: ?*mod.Node, request: ?*const ReadRequest, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const parameters = request orelse return .invalidState;
    const call = begin(handle, context, completion, parameters.options) catch |err| return beginCode(err);
    call.submit(mod.Node.read, .{parameters.range()}, Bridge.bytes);
    return .ok;
}

/// Begins replacing an asset's contents, staged until `inferise_storage_save`.
///
/// The staged contents start empty. Write into them with `inferise_storage_write`
/// or `inferise_storage_append`; `inferise_storage_save` commits atomically, and
/// `inferise_storage_close` discards. Freeing the node discards too.
///
/// - `handle`: The node the operation runs against.
/// - `request`: The content type and any per-call overrides; byte fields are ignored.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_open(handle: ?*mod.Node, request: ?*const WriteRequest, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const parameters = request orelse return .invalidState;
    const call = begin(handle, context, completion, parameters.options) catch |err| return beginCode(err);
    // Recorded before submitting, since the backend reads it off the node when the
    // session commits — but only once the call is certain to be submitted, so a
    // refused call leaves the node as it found it.
    if (parameters.content_type) |text| {
        call.node.setContentType(std.mem.span(text)) catch |err| {
            call.abandon();
            return ErrorCode.from(err);
        };
    }
    call.submit(mod.Node.open, .{}, Bridge.empty);
    return .ok;
}

/// Ends a write session without committing it, leaving the asset untouched.
///
/// The counterpart to `inferise_storage_save`, and not an error path. Whatever was
/// staged is discarded; nothing here can overwrite the asset. Synchronous, and safe
/// to call when no session is open.
///
/// - `handle`: The node whose session is ended.
/// - Returns: `ok`, or `invalidState` when uninitialised or the handle is null.
export fn inferise_storage_close(handle: ?*mod.Node) ErrorCode {
    if (acquireRuntime() == null) return .invalidState;
    defer releaseRuntime();
    const node = handle orelse return .invalidState;
    node.close();
    return .ok;
}

/// Reports whether a replacement is staged and awaiting a commit.
///
/// Synchronous and advisory: another call may commit or discard the session the
/// instant this returns, so it answers "did I open one" rather than gating anything.
/// False when the handle is null or the library is not initialised, which is
/// indistinguishable from there being no session.
///
/// - `handle`: The node to test.
/// - Returns: True when a session is open on the node.
export fn inferise_storage_is_open(handle: ?*mod.Node) bool {
    if (acquireRuntime() == null) return false;
    defer releaseRuntime();
    const node = handle orelse return false;
    return node.isOpen();
}

/// Overwrites part of an asset that must already exist.
///
/// Edits in place rather than staging a replacement, so it is neither atomic nor
/// durable on its own: another reader can observe it part-way, and
/// `inferise_storage_save` is what makes it survive a crash. Inside a session the same
/// call builds the staged contents instead. Reports `notFound` when the asset does not
/// exist, since a write never creates, and fails rather than leaving a sparse hole at
/// an offset past the end. The payload is copied, so it need only survive this call.
///
/// - `handle`: The node the operation runs against.
/// - `request`: The bytes, offset, length cap, and any per-call overrides.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_write(handle: ?*mod.Node, request: ?*const WriteRequest, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const parameters = request orelse return .invalidState;
    const call = begin(handle, context, completion, parameters.options) catch |err| return beginCode(err);
    const payload = call.context.adopt(parameters.slice()) orelse {
        call.abandon();
        return .outOfMemory;
    };
    call.submit(mod.Node.write, .{ payload, parameters.offset, parameters.writeLength() }, Bridge.empty);
    return .ok;
}

/// Appends to an asset that must already exist.
///
/// Extends without reading what is already stored, and inside a session it is how a
/// body is built a piece at a time — which is what lets an asset larger than memory be
/// stored across C. Reports `notFound` when the asset does not exist. Neither atomic
/// nor durable on its own; the payload is copied, so it need only survive this call.
/// Two appends submitted back to back may run in either order, so a caller building a
/// body chains each from the previous one's completion.
///
/// - `handle`: The node the operation runs against.
/// - `request`: The bytes to append, and any per-call overrides.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_append(handle: ?*mod.Node, request: ?*const WriteRequest, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const parameters = request orelse return .invalidState;
    const call = begin(handle, context, completion, parameters.options) catch |err| return beginCode(err);
    const payload = call.context.adopt(parameters.slice()) orelse {
        call.abandon();
        return .outOfMemory;
    };
    call.submit(mod.Node.append, .{payload}, Bridge.empty);
    return .ok;
}

/// Shrinks an asset to at most `length` bytes.
///
/// Truncation is shrink-only: a length at or past the current size is a no-op rather
/// than a zero-extension. `bundle://` reports `unsupported`, being read-only, and so
/// does `http://` for any non-zero length — HTTP has no verb for shrinking an object
/// to a chosen size.
///
/// - `handle`: The node the operation runs against.
/// - `length`: The size to shrink to.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_truncate(handle: ?*mod.Node, length: u64, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    call.submit(mod.Node.truncate, .{length}, Bridge.empty);
    return .ok;
}

/// Commits a staged replacement, or flushes the asset when none is staged.
///
/// With a session open this is the commit point: the staged contents are made
/// durable and swapped in atomically, and the session ends whether it succeeds or
/// fails. With no session open it makes writes that already landed durable, and
/// `memory://` and `bundle://` succeed without doing anything.
///
/// - `handle`: The node the operation runs against.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_save(handle: ?*mod.Node, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    call.submit(mod.Node.save, .{}, Bridge.empty);
    return .ok;
}

/// Deletes an asset, failing if it is not there.
///
/// Reports `notFound` rather than succeeding quietly, so a caller deleting something
/// it believed existed learns that it did not. Not durable: making an unlink survive
/// a crash needs a directory sync this library does not perform. `bundle://` reports
/// `unsupported`, being read-only.
///
/// - `handle`: The node the operation runs against.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_remove(handle: ?*mod.Node, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    call.submit(mod.Node.remove, .{}, Bridge.empty);
    return .ok;
}

/// Moves the asset to another address, reporting where it landed.
///
/// `mv`'s rule: a destination that already exists **as a directory** takes the
/// asset inside it, and anything else is a rename onto the destination itself.
/// Which of the two happens is decided from the destination's state at the moment
/// of the call. The address it lands at comes back in `bytes`/`length` and must be
/// released with `inferise_storage_free`; a caller wanting a handle for it passes
/// that text to `inferise_storage_node_create`.
///
/// **Both handles must stay valid until the completion fires**, and both must name
/// the same scheme — moving between two of them is a copy the caller writes.
/// `handle` is finished on success: an address is the identity and cannot follow
/// the asset, so operations on it fail as `notFound` afterwards.
///
/// Reports `busy` when either node has a session open. Every other operation waits
/// for the session ahead of it; this one cannot, because a session commits by
/// renaming onto the very path being moved.
///
/// The one `options` given governs the whole move, both halves of it, rather than
/// one request — a caller wanting different bounds on the two is describing two
/// operations.
///
/// - `handle`: The node the operation runs against.
/// - `destination`: Where to move the asset; a directory address takes it inside.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_move(handle: ?*mod.Node, destination: ?*mod.Node, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    const target = destination orelse {
        call.abandon();
        return .invalidState;
    };
    // The same options govern the destination's backend too: one `Options`
    // describes the move, not the request that happens to be sent first.
    applyOptions(call.current, target, options) catch {
        call.abandon();
        return .outOfMemory;
    };
    call.submit(mod.Node.moveTo, .{target}, Bridge.address);
    return .ok;
}

/// Resolves the address through every symbolic link.
///
/// Reports the canonical address in the result's bytes, as
/// `inferise_storage_move` reports where an asset landed: the text to hand to
/// `inferise_storage_node_create` for a handle at it. The address keeps the node's
/// scheme, so a `container://` node answers a `container://` address, and one whose
/// links lead out of the container reports `invalidUrl`. `notFound` when nothing is
/// there, a dangling link included; `memory://`, `bundle://` and `http://` report
/// `unsupported`.
///
/// - `handle`: The node the operation runs against.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_resolve(handle: ?*mod.Node, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    call.submit(mod.Node.resolve, .{}, Bridge.address);
    return .ok;
}

/// Reports whether anything exists at the address.
///
/// Answers presence without moving bytes. A zero-length asset exists, so a caller
/// deciding whether there is anything worth reading wants `inferise_storage_is_empty`
/// instead. A directory address answers true on the local backends, which is what
/// makes it usable before a walk.
///
/// - `handle`: The node the operation runs against.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_exists(handle: ?*mod.Node, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    call.submit(mod.Node.exists, .{}, Bridge.boolean);
    return .ok;
}

/// Reports whether the asset is present but holds no bytes.
///
/// The question `exists` cannot answer: a zero-length asset exists, so a caller
/// deciding whether there is anything to read needs this rather than that.
/// Reports `notFound` when nothing is there, keeping "absent" and "empty"
/// distinct. Populates the node's attributes on the way, since the size is what
/// answers the question.
///
/// - `handle`: The node the operation runs against.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_is_empty(handle: ?*mod.Node, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    call.submit(mod.Node.isEmpty, .{}, Bridge.boolean);
    return .ok;
}

/// Populates the node's attributes in place.
///
/// Size, type, and timestamps without moving the body, which is the whole reason to
/// ask rather than read; the values are then read back with
/// `inferise_storage_node_attributes`. Reports `notFound` when nothing is there, so
/// absent attributes are never reported as zeroes. `created` is always absent for
/// `file://` and `http://`, neither of which carries a creation time. Invalidates any
/// attribute string previously borrowed from the node.
///
/// - `handle`: The node the operation runs against.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_fetch_attributes(handle: ?*mod.Node, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    call.submit(mod.Node.fetchAttributes, .{}, Bridge.empty);
    return .ok;
}

/// Lists the immediate children of the directory the node addresses, on the pool.
///
/// `inferise_storage_list_open` with the work off the caller's thread: the children
/// arrive in the result's bytes as canonical addresses separated by `\n`, which no
/// canonical address can hold, and are released with `inferise_storage_free`.
///
/// - `handle`: The directory whose children are listed.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_list(handle: ?*mod.Node, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    call.submit(listAddresses, .{}, Bridge.bytes);
    return .ok;
}

/// Reports the bytes free to this user on the volume holding the address.
///
/// `file://` and `container://` measure the filesystem on Darwin, using the nearest
/// existing ancestor when the address does not exist yet, so a caller can ask
/// before creating a directory; a path that exists but cannot be reached reports
/// `permission`. Every other scheme, and every other platform, answers with
/// `present` false, for unknown. The answer is in `value`.
///
/// - `handle`: The node the operation runs against.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_available_space(handle: ?*mod.Node, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    call.submit(mod.Node.availableSpace, .{}, Bridge.quantity);
    return .ok;
}

/// Streams a read into the caller's chunk callback.
///
/// Unlike `read`, the asset is never held whole. The transfer runs against one
/// descriptor — or, for `memory://`, under the store's read lock — so it can never
/// observe a session commit half-applied: the bytes are the ones from before the
/// commit or the ones from after it. It is **not** isolated from the in-place
/// mutations on disk, which write through their own descriptor and can land partway
/// through a transfer.
///
/// - `handle`: The node the operation runs against.
/// - `request`: The byte range to stream, and any per-call overrides.
/// - `chunk`: Invoked for each run of bytes as it is produced.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_stream(handle: ?*mod.Node, request: ?*const ReadRequest, chunk: ?Chunk, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const parameters = request orelse return .invalidState;
    const sink = chunk orelse return .invalidState;
    const call = begin(handle, context, completion, parameters.options) catch |err| return beginCode(err);

    if (!call.context.bufferChunks()) {
        call.abandon();
        return .outOfMemory;
    }
    call.context.chunk = sink;
    call.submit(mod.Node.streamTo, .{ &call.context.writer, parameters.range() }, Bridge.empty);
    return .ok;
}

/// Creates the directory the node addresses, and every missing parent above it.
///
/// Succeeds when the directory is already there. With `has_mode` set, `mode` is
/// applied to the leaf exactly — after creation, so the umask cannot narrow it —
/// and to an existing leaf too; only its permission bits are used, and Windows
/// ignores it. Reports `notADirectory` when an asset occupies the address or a
/// parent. `memory://` stores nothing for a directory, so there it only checks that
/// nothing is in the way; `bundle://` and `http://` report `unsupported`.
///
/// - `handle`: The node the operation runs against.
/// - `mode`: The POSIX mode for the leaf; read only when `has_mode` is set.
/// - `has_mode`: Whether `mode` is given, standing in for Zig's optional.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_create_directory(handle: ?*mod.Node, mode: u32, has_mode: bool, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    const leaf_mode: ?u32 = if (has_mode) mode else null;
    call.submit(mod.Node.createDirectory, .{leaf_mode}, Bridge.empty);
    return .ok;
}

/// Removes the directory the node addresses and everything beneath it.
///
/// The recursive counterpart to `inferise_storage_remove`, which stays asset-only.
/// Reports `notFound` when nothing is there and `notADirectory` when the address
/// names an asset or a symbolic link, which is never followed; a link inside the
/// tree is unlinked rather than descended. An empty path names a root and is refused
/// with `invalidUrl`. Not atomic on disk and not durable. `bundle://` and `http://`
/// report `unsupported`.
///
/// - `handle`: The node the operation runs against.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_remove_tree(handle: ?*mod.Node, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    call.submit(mod.Node.removeTree, .{}, Bridge.empty);
    return .ok;
}

/// Sets the POSIX mode of the asset or directory the node addresses.
///
/// Only the permission bits are used. Reports `notFound` when nothing is there;
/// Windows and `memory://`, which keep no mode, succeed without acting once the
/// address is known to exist. `bundle://` and `http://` report `unsupported`.
///
/// - `handle`: The node the operation runs against.
/// - `mode`: The POSIX mode to apply.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_set_permissions(handle: ?*mod.Node, mode: u32, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    call.submit(mod.Node.setPermissions, .{mode}, Bridge.empty);
    return .ok;
}

// -----------------------------------------------------------------------------
// Enumeration
//
// Pull-based rather than completion-based: the consumer decides when to advance.
// `next` performs I/O on disk-backed walks, so drive it from a task rather than a
// latency-sensitive thread.

/// Opens a walk over every asset beneath the address.
///
/// Pull-based rather than completion-based, because a disk walk recurses and one page
/// of results can be arbitrarily large: the consumer decides when to advance. The walk
/// yields only assets, never the directories between them, and must be closed with
/// `inferise_storage_enumerate_close` even when abandoned part-way. `http://` reports
/// `unsupported`, having no listing verb at all.
///
/// - `handle`: The directory whose contents are walked.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `out`: Where the open walk is written; the caller must close it.
/// - Returns: `ok`, or the code for why the walk could not be opened.
export fn inferise_storage_enumerate_open(handle: ?*mod.Node, options: ?*const Options, out: ?**mod.NodeIterator) ErrorCode {
    return openIterator(handle, options, out, mod.Node.enumerate);
}

/// Opens a listing of the immediate children of the directory the node addresses.
///
/// One level, unlike `inferise_storage_enumerate_open`, and directories are
/// included: a child directory's URL ends in a separator, so a handle built from it
/// reports `inferise_storage_node_is_directory` true. Each URL is built from the
/// node's own address, so it stays in the node's scheme and beneath its root. The
/// children are collected here, in no guaranteed order, and are read back with
/// `inferise_storage_enumerate_next` and released with
/// `inferise_storage_enumerate_close` exactly as a walk is. Reports `notFound`
/// when the directory does not exist and `notADirectory` when an asset occupies the
/// address; `bundle://` and `http://` report `unsupported`.
///
/// - `handle`: The directory whose children are listed.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `out`: Where the open listing is written; the caller must close it.
/// - Returns: `ok`, or the code for why the listing could not be opened.
export fn inferise_storage_list_open(handle: ?*mod.Node, options: ?*const Options, out: ?**mod.NodeIterator) ErrorCode {
    return openIterator(handle, options, out, mod.Node.list);
}

/// Opens the file behind the address as a raw handle, which the caller then owns.
///
/// Synchronous, like opening a listing: a handle is a resource, not a result. The
/// handle is a descriptor on POSIX and a `HANDLE` on Windows, closed with the
/// platform's own call. `read` reads from the start; `write` writes from the start,
/// emptied first with `truncate`; `append` writes from the end the file had when it
/// was opened. With `create` a missing file, and any missing parent, is made;
/// without it a missing file is `notFound`. Writes go in place, outside sessions, so
/// `write` and `append` report `busy` while the node has a session open. `file://`
/// and `container://` open a file; the other schemes report `unsupported`.
///
/// - `handle`: The node whose file is opened.
/// - `mode`: What the handle is for.
/// - `create`: Make the file when it is missing.
/// - `truncate`: Empty the file first; `write` mode only.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `out`: Where the handle is written; untouched on failure.
/// - Returns: `ok`, or the code for why the file could not be opened.
export fn inferise_storage_open_file(handle: ?*mod.Node, mode: c_int, create: bool, truncate: bool, options: ?*const Options, out: ?*FileHandle) ErrorCode {
    const node = handle orelse return .invalidState;
    const current = acquireRuntime() orelse return .invalidState;
    defer releaseRuntime();
    const out_handle = out orelse return .invalidState;
    // Taken as the raw integer and checked: a value the enum does not name would be
    // undefined behaviour the moment it became one.
    const known = std.enums.fromInt(OpenMode, mode) orelse return .invalidState;

    applyOptions(current, node, options) catch |err| return ErrorCode.from(err);
    const file = node.openFile(.{ .mode = known.mode(), .create = create, .truncate = truncate }) catch |err| return ErrorCode.from(err);
    out_handle.* = file.handle;
    return .ok;
}

/// Advances the walk by one asset, or the listing by one child.
///
/// Exhaustion is reported as success with a null `url` and a `length` of zero rather
/// than as an error, so a caller loops until one of them says stop. The URL is
/// borrowed until the following call or the close, so a caller keeping it must copy
/// it. Performs I/O on disk-backed walks, so it belongs on a task rather than a
/// latency-sensitive thread.
///
/// - `handle`: The walk to advance.
/// - `url`: Where the next URL's bytes are written, or null once exhausted.
/// - `length`: Where that URL's byte count is written.
/// - Returns: `ok`, or the code for why the walk could not advance.
export fn inferise_storage_enumerate_next(handle: ?*mod.NodeIterator, url: ?*?[*]const u8, length: ?*usize) ErrorCode {
    const iterator = handle orelse return .invalidState;
    const url_out = url orelse return .invalidState;
    const length_out = length orelse return .invalidState;

    const next = iterator.next() catch |err| return ErrorCode.from(err);
    if (next) |text| {
        url_out.* = text.ptr;
        length_out.* = text.len;
    } else {
        url_out.* = null;
        length_out.* = 0;
    }
    return .ok;
}

/// Releases the walk and everything it holds.
///
/// Required even on a walk abandoned part-way, because a disk-backed iterator holds an
/// open directory handle that nothing else will close. Every URL previously yielded is
/// invalid afterwards, and null is accepted and does nothing.
///
/// Deliberately independent of the library's initialisation state, on the same
/// terms as `inferise_storage_node_free`: refusing to close after
/// `inferise_storage_deinit` would leak the directory handle, not protect it.
///
/// - `handle`: The walk to release.
export fn inferise_storage_enumerate_close(handle: ?*mod.NodeIterator) void {
    const iterator = handle orelse return;
    iterator.close();
    Runtime.allocator().destroy(iterator);
}

// -----------------------------------------------------------------------------
// Request payloads

/// Parameters for `read`, kept in a struct so the C signature stays readable.
pub const ReadRequest = extern struct {
    const Self = @This();

    offset: u64 = 0,
    /// Bytes to read; `has_length` false means "to the end".
    length: u64 = 0,
    has_length: bool = false,
    options: ?*const Options = null,

    /// This request's range, in the byte layer's terms.
    ///
    /// C has no optional, so the header spells "to the end" as a flag; this is
    /// where that convention is translated once rather than at each entry point.
    /// - Returns: The request's range.
    fn range(self: *const Self) mod.Range {
        return .{
            .offset = self.offset,
            .length = if (self.has_length) self.length else mod.Range.unlimited,
        };
    }
};

/// Parameters for `open`, `write`, and `append`.
pub const WriteRequest = extern struct {
    const Self = @This();

    bytes: ?[*]const u8 = null,
    length: usize = 0,
    offset: u64 = 0,
    /// How many bytes of `bytes` to lay down; `has_limit` false means all of them.
    limit: u64 = 0,
    has_limit: bool = false,
    /// `open` only: the content type to record, or null to infer it from the URL.
    content_type: ?[*:0]const u8 = null,
    options: ?*const Options = null,

    /// Reports the bytes this request carries.
    ///
    /// Rebuilds a slice from the pointer-and-length pair C has to pass separately, and
    /// yields an empty slice for a null pointer so a bodyless call is ordinary rather
    /// than a special case. The bytes are the caller's and are borrowed only until the
    /// submitting entry point copies them.
    ///
    /// - Returns: The bytes the request carries, empty when it carries none.
    fn slice(self: *const Self) []const u8 {
        const pointer = self.bytes orelse return &.{};
        return pointer[0..self.length];
    }

    /// Converts this request's cap into the byte layer's terms.
    ///
    /// The write counterpart to `range`: an absent cap means "all of the buffer",
    /// which the byte layer spells as a saturating sentinel rather than a flag.
    /// - Returns: The cap, saturating at `Range.unlimited` when unset.
    fn writeLength(self: *const WriteRequest) u64 {
        return if (self.has_limit) self.limit else mod.Range.unlimited;
    }
};

/// Delivers one chunk of a streamed read. Bytes are borrowed for the call only.
pub const Chunk = *const fn (context: ?*anyopaque, bytes: ?[*]const u8, length: usize) callconv(.c) void;

// -----------------------------------------------------------------------------
// Internals

/// The validated pieces every operation needs.
///
/// Holds the runtime taken by `begin` for as long as the call lasts, so exactly one
/// of `submit` or `abandon` must be reached on every path out of an entry point.
const Call = struct {
    const Self = @This();

    current: *Runtime,
    node: *mod.Node,
    context: *CallContext,

    /// Submits `method` against this call's node, and lets go of the runtime.
    ///
    /// The call's options are written onto the node's own backend by `begin`, not
    /// routed to a separate instance: a node owns its backend, so there is nothing
    /// shared between nodes for two calls to race over.
    ///
    /// - `operation`: The library function to invoke, taking the node first.
    /// - `extra`: Arguments beyond the node.
    /// - `bridge`: Completion bridge matching this operation's result type.
    fn submit(self: Self, comptime operation: anytype, extra: anytype, comptime bridge: anytype) void {
        // Released only once the operation is in the group, which is the point from
        // which `node_async.deinit` can wait for it instead.
        defer releaseRuntime();

        // The bridge's result type names the operation's payload, so the typed
        // completion is derived rather than restated per call site.
        const Payload = @typeInfo(@typeInfo(@TypeOf(bridge)).@"fn".param_types[1].?).error_union.payload;
        const completion: mod.Completion(Payload) = .{ .context = self.context, .function = bridge };
        self.current.node_async.submit(
            operation,
            .{self.node} ++ extra,
            completion,
        );
    }

    /// Drops a call that will never be submitted, releasing everything `begin` took.
    ///
    /// No callback fires for an abandoned call — the entry point reports the failure
    /// through its return code instead.
    fn abandon(self: Self) void {
        self.context.release();
        releaseRuntime();
    }
};

/// Validates the library state and the caller's arguments, and allocates the
/// per-call context the completion bridge unwraps.
///
/// The first thing every asynchronous entry point does, and the thing that takes the
/// runtime: exactly one of `submit` or `abandon` must be reached on every path out of
/// that entry point, or the runtime is never handed back and
/// `inferise_storage_deinit` cannot drain. The call's options are written onto the
/// node's own backend here, every field stated, so no earlier call's override
/// survives into this one. Nothing has been submitted when it fails, so no completion
/// will fire and the caller learns the outcome from the return value.
///
/// - `handle`: The caller's node handle.
/// - `user`: The caller's opaque context.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - Returns: The validated call, or null when the library is uninitialised or an argument is missing.
fn begin(handle: ?*mod.Node, user: ?*anyopaque, completion: ?Completion, options: ?*const Options) BeginError!Call {
    const current = acquireRuntime() orelse return BeginError.Uninitialised;
    // Every failure below hands the runtime straight back; a success passes it to
    // the returned `Call`, which releases it in `submit` or `abandon`.
    errdefer releaseRuntime();
    const node = handle orelse return BeginError.Uninitialised;
    const callback = completion orelse return BeginError.Uninitialised;
    applyOptions(current, node, options) catch return BeginError.NoMemory;
    const context = CallContext.create(callback, user, options) orelse return BeginError.NoMemory;
    return .{ .current = current, .node = node, .context = context };
}

/// Why a call could not be started.
///
/// Distinguished so an allocation failure is not reported as a null argument: a C
/// caller can retry the first and never the second, and collapsing them told it the
/// wrong thing.
const BeginError = error{
    /// The library is uninitialised, or a required argument was null.
    Uninitialised,
    /// An allocation failed while preparing the call.
    NoMemory,
};

/// Maps a start-up failure onto the code a C caller sees.
///
/// Separate from `ErrorCode.from` because these failures happen before an
/// operation exists: nothing was submitted, so no completion will ever fire and
/// the caller learns the outcome from the return value alone.
///
/// - `err`: Why the call could not be started.
/// - Returns: The matching code.
fn beginCode(err: BeginError) ErrorCode {
    return switch (err) {
        BeginError.Uninitialised => .invalidState,
        BeginError.NoMemory => .outOfMemory,
    };
}

/// Builds a node handle on the runtime's allocator, `Io` and environment.
///
/// The shared tail of the two constructors, which differ only in how the address
/// is read.
///
/// - `current`: The runtime whose defaults the node adopts.
/// - `node`: The node to place on the heap, owned by the handle on success.
/// - Returns: The handle, or null when it could not be made.
fn adoptHandle(current: *const Runtime, node: mod.Node) ?*mod.Node {
    const allocator = Runtime.allocator();
    var built = node;
    const handle = allocator.create(mod.Node) catch {
        built.deinit();
        return null;
    };
    handle.* = built;
    applyOptions(current, handle, null) catch {
        handle.deinit();
        allocator.destroy(handle);
        return null;
    };
    return handle;
}

/// Writes one call's configuration onto the node's own backend, every field stated.
///
/// A field the call leaves null — or the whole struct — takes the process default,
/// so a configured call's override is gone again by the next call that does not
/// repeat it: options describe the call, not the node. Copied rather than borrowed,
/// for two reasons: the caller's strings need only survive submission, and a handle
/// outlives `inferise_storage_deinit`, which frees the runtime's own. A session is
/// unaffected by a later call changing them, since it fixed its destination at
/// `open`.
///
/// Safe because the backend belongs to this node alone, and the setters swap under
/// a lock while readers take copies — an earlier call on this node may still be
/// resolving through the value being replaced. Overlapping calls with different
/// options on one node each run under whichever was written last; that is the
/// caller's ordering to choose, as for two `write(2)`s.
///
/// - `current`: The runtime whose defaults fill what the call leaves unset.
/// - `node`: The node whose backend is configured.
/// - `options`: The call's options, or null for the process defaults throughout.
fn applyOptions(current: *const Runtime, node: *mod.Node, options: ?*const Options) mod.StorageError!void {
    const config: Options = if (options) |given| given.* else .{};
    const io = Runtime.io();
    switch (node.backend) {
        .file => |*file| try file.setRoot(io, spanOptional(config.file_root) orelse current.file_root),
        .container => |*container| try container.setRoot(io, spanOptional(config.container_root) orelse current.container_root),
        .bundle => |*bundle| try bundle.setDefaultBundlePath(io, spanOptional(config.bundle_path) orelse current.bundle_path),
        // A flag rather than zero for "unset", because zero is a real value here —
        // it means "no bound" — and a struct carrying only a root must not clear a
        // process default by saying nothing.
        .http, .https => |*http| {
            http.timeout_ms = if (config.has_timeout_ms) config.timeout_ms else current.timeout_ms;
            http.max_body_bytes = if (config.has_max_body_bytes) config.max_body_bytes else current.max_body_bytes;
        },
        .memory => {},
    }
}

/// Borrows an optional C string as a slice.
///
/// - `text`: The C string, or null.
/// - Returns: The text without its terminator, or null.
fn spanOptional(text: ?[*:0]const u8) ?[]const u8 {
    const value = text orelse return null;
    return std.mem.span(value);
}

/// Carries the C callback and the caller's context through a Zig completion.
///
/// Heap-allocated per operation and freed by the callback. A shared static would
/// race the moment two operations were in flight — which, with a concurrent `Io`,
/// is the normal case rather than the exceptional one.
const CallContext = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    completion: Completion,
    user: ?*anyopaque,
    /// Where streamed chunks go, when this call is a stream.
    chunk: ?Chunk = null,
    /// Buffer backing `writer`, allocated only for a stream.
    ///
    /// Not inline: every call carries a context, and a 64 KiB one is past the
    /// allocator's largest size class, so each `exists` cost a `mmap` and `munmap`.
    writer_buffer: ?[]u8 = null,
    /// The sink handed to the byte layer for a streamed read.
    writer: std.Io.Writer,
    /// Owned copy of the caller's write payload.
    ///
    /// The operation runs after submission returns, so borrowing the caller's
    /// buffer would be a use-after-free the moment a Swift `withUnsafeBytes`
    /// scope closed. Copying here makes the C contract "valid for the call"
    /// rather than "valid until the callback", which is the difference between an
    /// API that is easy to use correctly and one that is not.
    payload: ?[]const u8 = null,
    /// Owned copy of the caller's key, for the partial-document operations.
    ///
    /// A second buffer rather than a second use of `payload`: `setKey` carries
    /// both a key and a value, and both have to outlive the submitting call.
    key: ?[]const u8 = null,

    /// Allocates a context for one operation, or null when allocation fails.
    ///
    /// Heap-allocated because it must outlive the submitting call — the callback
    /// runs later, on another thread, and unwraps this from an opaque pointer.
    ///
    /// - `completion`: Invoked exactly once when the operation finishes.
    /// - `user`: The caller's opaque context.
    /// - `options`: Per-call overrides, or null for the process defaults.
    /// - Returns: The context, or null when allocation fails.
    fn create(completion: Completion, user: ?*anyopaque, options: ?*const Options) ?*Self {
        const allocator = Runtime.allocator();
        const context = allocator.create(Self) catch return null;
        context.* = .{
            .allocator = allocator,
            .completion = completion,
            .user = user,
            // Unbuffered until `bufferChunks`: only a stream writes through it.
            .writer = .{ .vtable = &ChunkSink.vtable, .buffer = &.{} },
        };

        // Overrides are not held here: `begin` writes them onto the node's own
        // backend, which is what lets them outlive a single call.
        _ = options;
        return context;
    }

    /// Gives a stream's sink a buffer, so small writes coalesce into fewer chunks.
    ///
    /// - Returns: Whether the buffer could be allocated.
    fn bufferChunks(self: *Self) bool {
        const buffer = self.allocator.alloc(u8, ChunkSink.buffer_size) catch return false;
        self.writer_buffer = buffer;
        self.writer.buffer = buffer;
        return true;
    }

    /// Takes an owned copy of the caller's write payload.
    ///
    /// Copying is what makes the C contract "valid for the call" rather than
    /// "valid until the callback": a scoped Swift buffer is gone the moment
    /// submission returns.
    ///
    /// - `bytes`: The bytes to copy.
    /// - Returns: The owned copy, or null when allocation fails.
    fn adopt(self: *Self, bytes: []const u8) ?[]const u8 {
        const copy = self.allocator.dupe(u8, bytes) catch return null;
        self.payload = copy;
        return copy;
    }

    /// Takes an owned copy of the caller's key, or null when allocation fails.
    ///
    /// A second buffer beside `payload` because a partial write carries both a key
    /// and a value, and both have to outlive the submitting call.
    ///
    /// - `text`: The key to copy.
    /// - Returns: The owned copy, or null when allocation fails.
    fn adoptKey(self: *Self, text: []const u8) ?[]const u8 {
        const copy = self.allocator.dupe(u8, text) catch return null;
        self.key = copy;
        return copy;
    }

    /// Frees the context and everything it owns.
    ///
    /// The single release point for a call's allocations, so an operation that is
    /// abandoned before submission leaks nothing that one which ran would not.
    fn release(self: *Self) void {
        const allocator = self.allocator;
        if (self.payload) |bytes| allocator.free(bytes);
        if (self.key) |text| allocator.free(text);
        if (self.writer_buffer) |buffer| allocator.free(buffer);
        allocator.destroy(self);
    }

    /// Delivers `payload` and releases the context.
    ///
    /// Ends the call in one step so the completion cannot fire twice and the
    /// context cannot outlive it.
    ///
    /// - `payload`: The result to deliver.
    fn finish(self: *Self, payload: *const Result) void {
        const completion = self.completion;
        const user = self.user;
        self.release();
        in_callback = true;
        defer in_callback = false;
        completion(user, payload);
    }

    /// Recovers the context a completion was handed.
    ///
    /// The other half of passing this across C as an opaque pointer; keeping the
    /// cast in one place stops each bridge restating it.
    ///
    /// - `context`: The caller's opaque context, passed back untouched.
    /// - Returns: The context the completion was handed.
    fn unwrap(context: ?*anyopaque) *Self {
        return @ptrCast(@alignCast(context.?));
    }
};

/// A `std.Io.Writer` that forwards everything to a C chunk callback.
///
/// The buffer exists only so small writes coalesce; every drain hands the bytes
/// straight to the caller and reports them fully consumed, since a callback
/// cannot apply back-pressure.
const ChunkSink = struct {
    const Self = @This();

    const buffer_size: usize = 64 * 1024;

    const vtable: std.Io.Writer.VTable = .{ .drain = Self.drain };

    /// Hands buffered and pending bytes to the chunk callback.
    ///
    /// The `Io.Writer` contract in terms C understands. It exists so the byte
    /// layer can stream into a callback without knowing one is there.
    ///
    /// - `writer`: Where the bytes are written.
    /// - `data`: Buffers to write, in order.
    /// - `splat`: How many times to repeat the final buffer.
    /// - Returns: How many bytes of `data` were consumed.
    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const context: *CallContext = @fieldParentPtr("writer", writer);
        const sink = context.chunk orelse return error.WriteFailed;
        in_callback = true;
        defer in_callback = false;

        // Buffered bytes come first, then each slice in order.
        if (writer.end > 0) {
            sink(context.user, writer.buffer[0..writer.end].ptr, writer.end);
            writer.end = 0;
        }
        var consumed: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            if (slice.len == 0) continue;
            sink(context.user, slice.ptr, slice.len);
            consumed += slice.len;
        }
        // The final slice repeats `splat` times.
        const last = data[data.len - 1];
        if (last.len > 0) {
            var repeat: usize = 0;
            while (repeat < splat) : (repeat += 1) sink(context.user, last.ptr, last.len);
            consumed += last.len * splat;
        }
        return consumed;
    }
};

/// Translate Zig results into the C result struct.
///
/// One bridge per result shape rather than per operation, so the header carries a
/// single callback type.
const Bridge = struct {
    const Self = @This();

    /// Completes an operation that produced bytes.
    ///
    /// The bridge for the one result type the caller must release, which is why
    /// the buffer is handed over rather than copied.
    ///
    /// - `context`: The caller's opaque context, passed back untouched.
    /// - `result`: The operation's outcome.
    fn bytes(context: ?*anyopaque, result: mod.StorageError![]u8) void {
        var payload: Result = .{ .code = .ok };
        if (result) |value| {
            payload.bytes = value.ptr;
            payload.length = value.len;
        } else |err| {
            payload.code = ErrorCode.from(err);
        }
        CallContext.unwrap(context).finish(&payload);
    }

    /// Completes an operation that produced no value.
    ///
    /// Covers every mutation and, because a streamed read reports through it, is
    /// also where buffered chunks are flushed before success is announced.
    ///
    /// - `context`: The caller's opaque context, passed back untouched.
    /// - `result`: The operation's outcome.
    fn empty(context: ?*anyopaque, result: mod.StorageError!void) void {
        var payload: Result = .{ .code = .ok };
        if (result) |_| {} else |err| payload.code = ErrorCode.from(err);

        const call_context = CallContext.unwrap(context);
        // A streamed read may leave bytes buffered in the sink; deliver them
        // before reporting completion.
        if (call_context.chunk != null and payload.code == .ok) {
            call_context.writer.flush() catch {
                payload.code = .permanent;
            };
        }
        call_context.finish(&payload);
    }

    /// Completes an operation that produced a node, reporting its address.
    ///
    /// A `Node` has no C spelling and a second handle would be the first one this
    /// library creates on a caller's behalf, needing a lifetime rule of its own. The
    /// canonical address needs neither: it goes back through the same `bytes` field
    /// every other result uses, released with `inferise_storage_free`, and a caller
    /// that wants a handle passes it straight to `inferise_storage_node_create`.
    ///
    /// - `context`: The caller's opaque context, passed back untouched.
    /// - `result`: The operation's outcome.
    fn address(context: ?*anyopaque, result: mod.StorageError!mod.Node) void {
        var payload: Result = .{ .code = .ok };
        if (result) |value| {
            var landed = value;
            defer landed.deinit();
            if (Runtime.allocator().dupe(u8, landed.urlString())) |text| {
                payload.bytes = text.ptr;
                payload.length = text.len;
            } else |_| {
                payload.code = .outOfMemory;
            }
        } else |err| {
            payload.code = ErrorCode.from(err);
        }
        CallContext.unwrap(context).finish(&payload);
    }

    /// Completes a best-effort operation that produced a document, or nothing.
    ///
    /// Absent is not an error here: the format layer resolves a missing, corrupt,
    /// or unreadable document to null so a caller substitutes its own default.
    /// The code is therefore always `ok`, and null bytes are the answer.
    ///
    /// - `context`: The caller's opaque context, passed back untouched.
    /// - `result`: The operation's outcome.
    fn optionalBytes(context: ?*anyopaque, result: mod.StorageError!?[]u8) void {
        var payload: Result = .{ .code = .ok };
        if (result) |value| {
            if (value) |found| {
                payload.bytes = found.ptr;
                payload.length = found.len;
                payload.present = true;
            }
        } else |err| {
            payload.code = ErrorCode.from(err);
        }
        CallContext.unwrap(context).finish(&payload);
    }

    /// Completes an operation that answered a question.
    ///
    /// Carries its answer in `present` rather than in `bytes`, so a C caller
    /// never has to release anything to learn a yes or no.
    ///
    /// - `context`: The caller's opaque context, passed back untouched.
    /// - `result`: The operation's outcome.
    fn boolean(context: ?*anyopaque, result: mod.StorageError!bool) void {
        var payload: Result = .{ .code = .ok };
        if (result) |value| {
            payload.present = value;
        } else |err| payload.code = ErrorCode.from(err);
        CallContext.unwrap(context).finish(&payload);
    }

    /// Completes an operation that answered with a number, or with "unknown".
    ///
    /// Carries the number in `value` and whether there is one in `present`, so an
    /// unknown answer is never mistaken for zero.
    ///
    /// - `context`: The caller's opaque context, passed back untouched.
    /// - `result`: The operation's outcome.
    fn quantity(context: ?*anyopaque, result: mod.StorageError!?u64) void {
        var payload: Result = .{ .code = .ok };
        if (result) |answer| {
            if (answer) |value| {
                payload.value = value;
                payload.present = true;
            }
        } else |err| payload.code = ErrorCode.from(err);
        CallContext.unwrap(context).finish(&payload);
    }
};

/// Opens a walk or a listing, honouring the call's options, and hands it to C.
///
/// The whole of `inferise_storage_enumerate_open` and `inferise_storage_list_open`,
/// which differ only in which of the node's two iterators they open.
///
/// - `handle`: The directory to iterate.
/// - `options`: The call's options, or null for the process defaults.
/// - `out`: Where the open iterator is written; untouched on failure.
/// - `operation`: `Node.enumerate` or `Node.list`.
/// - Returns: `ok`, or the code for why it could not be opened.
fn openIterator(handle: ?*mod.Node, options: ?*const Options, out: ?**mod.NodeIterator, comptime operation: fn (*mod.Node) mod.StorageError!mod.NodeIterator) ErrorCode {
    const node = handle orelse return .invalidState;
    const current = acquireRuntime() orelse return .invalidState;
    defer releaseRuntime();
    const out_iterator = out orelse return .invalidState;

    // Written onto the node's own backend, exactly as `begin` does for the
    // submitted operations.
    applyOptions(current, node, options) catch |err| return ErrorCode.from(err);
    const allocator = Runtime.allocator();
    const iterator = allocator.create(mod.NodeIterator) catch return .outOfMemory;
    iterator.* = operation(node) catch |err| {
        allocator.destroy(iterator);
        return ErrorCode.from(err);
    };
    out_iterator.* = iterator;
    return .ok;
}

/// Collects one level of a listing as newline-separated canonical addresses.
///
/// - `node`: The directory whose children are listed.
/// - Returns: The addresses, owned by the caller and drawn from the node's allocator.
fn listAddresses(node: *mod.Node) mod.StorageError![]u8 {
    var listing = try node.list();
    defer listing.close();
    var text: std.Io.Writer.Allocating = .init(node.allocator);
    errdefer text.deinit();
    var first = true;
    while (try listing.next()) |url| {
        if (!first) text.writer.writeByte('\n') catch return mod.StorageError.OutOfMemory;
        text.writer.writeAll(url) catch return mod.StorageError.OutOfMemory;
        first = false;
    }
    return text.toOwnedSlice() catch mod.StorageError.OutOfMemory;
}

/// Copies an optional C string.
///
/// The process defaults have to outlive the `init` call that supplied them, and
/// a C caller's string need not, so they are copied on the way in.
///
/// - `allocator`: Allocator to draw from.
/// - `text`: The C string to copy, or null.
/// - Returns: An owned copy, or null when `text` was null.
fn dupeOptional(allocator: std.mem.Allocator, text: ?[*:0]const u8) std.mem.Allocator.Error!?[]const u8 {
    const value = text orelse return null;
    return try allocator.dupe(u8, std.mem.span(value));
}

/// Exposes an attribute string to C, borrowed for the node's lifetime.
///
/// Attributes are stored as slices but C wants NUL termination; the setters
/// allocate with a sentinel precisely so this can hand one back without copying.
///
/// - `value`: The value to encode.
/// - Returns: A NUL-terminated view of the attribute, or null when unset.
fn terminated(value: ?[:0]const u8) ?[*:0]const u8 {
    // No copy is needed: the node's attribute setters allocate with a sentinel
    // precisely so the stored slice is already NUL-terminated.
    const text = value orelse return null;
    return text.ptr;
}

// -----------------------------------------------------------------------------
// Unit Tests

test "ffi error codes cover the whole storage error set" {
    // Every case must map, or a failure would silently arrive as the wrong code.
    const names = comptime @typeInfo(mod.StorageError).error_set.error_names.?;
    inline for (names) |name| {
        const err = @field(mod.StorageError, name);
        try std.testing.expect(ErrorCode.from(err) != .ok);
    }
    try std.testing.expectEqual(13, names.len);
}

test "ffi read request maps onto a range" {
    const whole: ReadRequest = .{};
    try std.testing.expectEqual(mod.Range.unlimited, whole.range().length);

    const bounded: ReadRequest = .{ .offset = 4, .length = 8, .has_length = true };
    try std.testing.expectEqual(4, bounded.range().offset);
    try std.testing.expectEqual(8, bounded.range().length);
}

test "ffi write request exposes an empty slice for a null buffer" {
    const empty: WriteRequest = .{};
    try std.testing.expectEqual(0, empty.slice().len);

    const payload = "abc";
    const filled: WriteRequest = .{ .bytes = payload.ptr, .length = payload.len };
    try std.testing.expectEqualStrings("abc", filled.slice());
}
