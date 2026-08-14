// zlint-disable case-convention
// Every `export fn` below is a C symbol, so snake_case is required by the ABI
// rather than optional style. The rule cannot tell exported names from Zig ones.

const std = @import("std");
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

    /// The code a C caller sees for `err`.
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
        };
    }
};

/// The outcome of an asynchronous operation.
///
/// One shape for every operation, so the header carries a single callback type.
/// `bytes` is populated only by `read` and is owned by the caller from the moment
/// the callback fires: it must be released with `inferise_storage_free`.
pub const Result = extern struct {
    code: ErrorCode,
    bytes: ?[*]const u8 = null,
    length: usize = 0,
    /// The answer from `exists`; false for every other operation.
    present: bool = false,
};

/// Invoked exactly once per submitted operation, on whichever thread ran it.
pub const Completion = *const fn (context: ?*anyopaque, result: *const Result) callconv(.c) void;

/// Per-call overrides carrying the Swift façades' per-instance configuration.
///
/// This is how `StorageContainerService(applicationSupport:)` and
/// `StorageBundleService(bundle:)` reach the backends without a process-global
/// setter: the values travel with the call, so two service instances configured
/// differently cannot interfere.
pub const Options = extern struct {
    /// Overrides the resolved container directory for `container://`, in full.
    container_root: ?[*:0]const u8 = null,
    /// Overrides the default bundle for `bundle://`.
    bundle_path: ?[*:0]const u8 = null,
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

    /// Build the runtime, releasing every part again if a later step fails.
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
        }
        return created;
    }

    /// Hand back the allocator every library allocation comes from.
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

    /// Hand back the `Io` every node captures.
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

/// Take the runtime guard.
///
/// A spin lock rather than a mutex field: it is held for a pointer read and
/// nothing else, so parking a thread would cost more than the wait it saves.
fn lockRuntime() void {
    while (runtime_guard.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

/// Release the runtime guard.
///
/// Paired with `lockRuntime` at every site, which is what keeps the guard from
/// outliving the pointer read it protects.
fn unlockRuntime() void {
    runtime_guard.store(false, .release);
}

/// Take the runtime for the duration of one call.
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

/// Let go of a runtime taken by `acquireRuntime`.
///
/// Ends this call's claim on the runtime. Once the count reaches zero a pending
/// `deinit` may proceed, so this must not run until the operation is in the
/// group and `NodeAsync.deinit` can wait for it instead.
fn releaseRuntime() void {
    _ = runtime_users.fetchSub(1, .release);
}

/// A node handle as C sees it.
const NodeHandle = mod.Node;

/// An open walk as C sees it.
const IteratorHandle = mod.NodeIterator;

// -----------------------------------------------------------------------------
// Lifecycle

/// Initialise the library. Idempotent; returns `ok` if already initialised.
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

/// Wait for in-flight work, then release everything the library owns.
///
/// The worker pool is deliberately left running — see `Runtime.threaded`.
export fn inferise_storage_deinit() void {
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
    allocator.destroy(current);
}

/// The package version, as a static NUL-terminated string.
///
/// - Returns: The version text, owned by the library and valid for its lifetime.
export fn inferise_storage_version() [*:0]const u8 {
    return mod.Version.c_string.ptr;
}

/// Release bytes handed out by a `read` completion.
///
/// - `bytes`: The buffer a completion handed out, or null to do nothing.
/// - `length`: How many bytes it holds.
export fn inferise_storage_free(bytes: ?[*]const u8, length: usize) void {
    const pointer = bytes orelse return;
    Runtime.allocator().free(@constCast(pointer[0..length]));
}

// -----------------------------------------------------------------------------
// Diagnostics

/// Install a diagnostics callback, or pass null to return to stderr.
///
/// The message and scope are borrowed for the duration of the call only.
///
/// - `callback`: The sink diagnostics are delivered to, or null for stderr.
export fn inferise_storage_set_log_callback(callback: ?mod.LogCallback) void {
    mod.Logger.setCallback(callback);
}

/// Set the minimum severity that reaches the callback.
///
/// - `level`: The lowest severity that is still delivered.
export fn inferise_storage_set_log_level(level: mod.LogLevel) void {
    mod.Logger.setLevel(level);
}

// -----------------------------------------------------------------------------
// Nodes

/// Address `url`, returning a node handle, or null when the URL is malformed.
///
/// - `url`: The URL to address, NUL-terminated.
/// - Returns: A handle the caller must free, or null when the URL is malformed
///   or the library is uninitialised.
export fn inferise_storage_node_create(url: ?[*:0]const u8) ?*NodeHandle {
    const current = acquireRuntime() orelse return null;
    defer releaseRuntime();
    const text = url orelse return null;

    const allocator = Runtime.allocator();
    const node = allocator.create(NodeHandle) catch return null;
    // The environment is unavailable through `Io`, so `container://` resolves from
    // an explicit root rather than `$HOME`: the process default applied just below,
    // or a per-call override.
    node.* = mod.Node.init(allocator, Runtime.io(), .{ .block = .empty }, std.mem.span(text)) catch {
        allocator.destroy(node);
        return null;
    };
    // The node owns its backend, so a process-wide default is written onto that
    // backend rather than onto anything shared — two handles cannot interfere.
    switch (node.backend) {
        .container => |*container| {
            if (current.container_root) |root| container.root = root;
        },
        .bundle => |*bundle| {
            if (current.bundle_path) |path| bundle.default_bundle_path = path;
        },
        else => {},
    }
    return node;
}

/// Release a node handle. Null is accepted and does nothing.
///
/// Deliberately independent of the library's initialisation state: a handle
/// outliving `inferise_storage_deinit` must still be releasable, or it is stranded
/// for the life of the process.
///
/// - `handle`: The node to release.
export fn inferise_storage_node_free(handle: ?*NodeHandle) void {
    const node = handle orelse return;
    node.deinit();
    Runtime.allocator().destroy(node);
}

/// The node's URL, borrowed for the node's lifetime.
///
/// - `handle`: The node whose URL is wanted.
/// - `length`: Set to the URL's byte count, or null when the caller does not want it.
/// - Returns: The URL bytes, or null when the handle is null.
export fn inferise_storage_node_url(handle: ?*NodeHandle, length: ?*usize) ?[*]const u8 {
    const node = handle orelse return null;
    if (length) |out| out.* = node.urlString().len;
    return node.urlString().ptr;
}

/// The node's decoded address, borrowed for the node's lifetime.
///
/// For display only. Decoding is lossy for the characters that delimit a URL, so
/// this cannot be handed back to `inferise_storage_node_create` — use
/// `inferise_storage_node_url` for that.
///
/// - `handle`: The node whose address is wanted.
/// - `length`: Set to the byte count, or null when the caller does not want it.
/// - Returns: The decoded address, or null when the handle is null.
export fn inferise_storage_node_absolute_string(handle: ?*NodeHandle, length: ?*usize) ?[*]const u8 {
    const node = handle orelse return null;
    const text = node.absoluteString();
    if (length) |out| out.* = text.len;
    return text.ptr;
}

/// The node's scheme, borrowed for the node's lifetime. Never empty.
///
/// - `handle`: The node whose scheme is wanted.
/// - `length`: Set to the byte count, or null when the caller does not want it.
/// - Returns: The scheme text, or null when the handle is null.
export fn inferise_storage_node_scheme(handle: ?*NodeHandle, length: ?*usize) ?[*]const u8 {
    const node = handle orelse return null;
    const text = node.scheme().toString();
    if (length) |out| out.* = text.len;
    return text.ptr;
}

/// The node's authority, borrowed for the node's lifetime. Never empty — an
/// address carrying none takes the default.
///
/// - `handle`: The node whose host is wanted.
/// - `length`: Set to the byte count, or null when the caller does not want it.
/// - Returns: The host text, or null when the handle is null.
export fn inferise_storage_node_host(handle: ?*NodeHandle, length: ?*usize) ?[*]const u8 {
    const node = handle orelse return null;
    const text = node.host();
    if (length) |out| out.* = text.len;
    return text.ptr;
}

/// The node's key within its container, decoded and without a leading slash.
///
/// - `handle`: The node whose path is wanted.
/// - `length`: Set to the byte count, or null when the caller does not want it.
/// - Returns: The path text, or null when the handle is null.
export fn inferise_storage_node_path(handle: ?*NodeHandle, length: ?*usize) ?[*]const u8 {
    const node = handle orelse return null;
    const text = node.path();
    if (length) |out| out.* = text.len;
    return text.ptr;
}

/// Whether the address denotes a directory rather than an asset.
///
/// - `handle`: The node to inspect.
/// - Returns: Whether the address denotes a directory; false when the handle is null.
export fn inferise_storage_node_is_directory(handle: ?*NodeHandle) bool {
    const node = handle orelse return false;
    return node.isDirectory();
}

/// The content type the address implies, borrowed for the node's lifetime.
///
/// - `handle`: The node to inspect.
/// - `length`: Set to the byte count, or null when the caller does not want it.
/// - Returns: The inferred type, or null when the handle is null.
export fn inferise_storage_node_inferred_content_type(handle: ?*NodeHandle, length: ?*usize) ?[*]const u8 {
    const node = handle orelse return null;
    const text = node.inferredContentType();
    if (length) |out| out.* = text.len;
    return text.ptr;
}

/// Whether two handles address the same asset.
///
/// The comparison is the library's, not the caller's: two spellings of one
/// address are equal here even though their texts differ.
///
/// - `left`: The first address.
/// - `right`: The second address.
/// - Returns: Whether both name the same asset; false when either handle is null.
export fn inferise_storage_node_equals(left: ?*NodeHandle, right: ?*NodeHandle) bool {
    const first = left orelse return false;
    const second = right orelse return false;
    return first.eql(second);
}

/// A hash of the address, agreeing with `inferise_storage_node_equals`.
///
/// - `handle`: The node to hash.
/// - Returns: The hash, or zero when the handle is null.
export fn inferise_storage_node_hash(handle: ?*NodeHandle) u64 {
    const node = handle orelse return 0;
    return node.hash();
}

/// Discard every asset held by the process-wide `memory://` store.
///
/// **For tests**, so a suite can start from a known state; nothing in ordinary
/// use needs it. Does not touch sessions staged on live nodes, so a node with one
/// open will revive its key when it commits — call this with no live nodes.
///
/// Independent of the library's initialisation state, like the other handle-free
/// entry points.
export fn inferise_storage_memory_reset() void {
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

/// Read the whole document.
///
/// - `handle`: The node the operation runs against.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once; `bytes` is null when there is no usable
///   document. Release it with `inferise_storage_free`.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_json_load(handle: ?*NodeHandle, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    call.submit(mod.JsonFormat.loadData, .{}, Bridge.optionalBytes);
    return .ok;
}

/// Store `json` as the whole document, atomically.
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
export fn inferise_storage_json_save(handle: ?*NodeHandle, json: ?[*]const u8, length: usize, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const data = json orelse return .invalidState;
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    const payload = call.context.adopt(data[0..length]) orelse {
        call.abandon();
        return .outOfMemory;
    };
    call.submit(mod.JsonFormat.saveData, .{payload}, Bridge.boolean);
    return .ok;
}

/// Read one top-level key's value.
///
/// - `handle`: The node the operation runs against.
/// - `key`: The top-level key to read; needs only to survive this call.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once; `bytes` is null when the key is absent.
///   Release it with `inferise_storage_free`.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_json_get_key(handle: ?*NodeHandle, key: ?[*:0]const u8, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const name = key orelse return .invalidState;
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    const owned = call.context.adoptKey(std.mem.span(name)) orelse {
        call.abandon();
        return .outOfMemory;
    };
    call.submit(mod.JsonFormat.getKeyData, .{owned}, Bridge.optionalBytes);
    return .ok;
}

/// Merge `json` in under `key`, leaving every sibling key untouched.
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
export fn inferise_storage_json_set_key(handle: ?*NodeHandle, key: ?[*:0]const u8, json: ?[*]const u8, length: usize, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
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

/// Copy the node's currently-known attributes into `out`.
///
/// - `handle`: The node whose attributes are wanted.
/// - `out`: Where the attributes are written.
/// - Returns: `ok`, or `invalidState` when either argument is null.
export fn inferise_storage_node_attributes(handle: ?*NodeHandle, out: ?*Attributes) ErrorCode {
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
    // through the same allocator that owns the node.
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

/// Read an asset, delivering its bytes to the completion.
///
/// - `handle`: The node the operation runs against.
/// - `request`: The byte range to read, and any per-call overrides.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_read(handle: ?*NodeHandle, request: ?*const ReadRequest, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const parameters = request orelse return .invalidState;
    const call = begin(handle, context, completion, parameters.options) catch |err| return beginCode(err);
    call.submit(mod.Node.read, .{parameters.range()}, Bridge.bytes);
    return .ok;
}
/// Begin replacing an asset's contents, staged until `inferise_storage_save`.
///
/// The staged contents start empty. Write into them with `inferise_storage_write`
/// or `inferise_storage_append`; `inferise_storage_save` commits atomically, and
/// `inferise_storage_close` discards. Freeing the node discards too.
///
/// - `handle`: The node the operation runs against.
/// - `request`: The content type to record, and any per-call overrides. The byte
///   fields are ignored — nothing is written by this call.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_open(handle: ?*NodeHandle, request: ?*const WriteRequest, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const parameters = request orelse return .invalidState;
    const node = handle orelse return .invalidState;
    // Recorded before submitting: the backend reads it off the node when the
    // session commits.
    if (parameters.content_type) |text| {
        node.setContentType(std.mem.span(text)) catch return .outOfMemory;
    }

    const call = begin(handle, context, completion, parameters.options) catch |err| return beginCode(err);
    call.submit(mod.Node.open, .{}, Bridge.empty);
    return .ok;
}

/// End a write session without committing it, leaving the asset untouched.
///
/// The counterpart to `inferise_storage_save`, and not an error path. Whatever was
/// staged is discarded; nothing here can overwrite the asset. Synchronous, and safe
/// to call when no session is open.
///
/// - `handle`: The node whose session is ended.
/// - Returns: `ok`, or `invalidState` when the library is uninitialised or the
///   handle is null.
export fn inferise_storage_close(handle: ?*NodeHandle) ErrorCode {
    if (acquireRuntime() == null) return .invalidState;
    defer releaseRuntime();
    const node = handle orelse return .invalidState;
    node.close();
    return .ok;
}

/// Whether a replacement is staged and awaiting a commit.
///
/// - `handle`: The node to test.
/// - Returns: True when a session is open on the node.
export fn inferise_storage_is_open(handle: ?*NodeHandle) bool {
    if (acquireRuntime() == null) return false;
    defer releaseRuntime();
    const node = handle orelse return false;
    return node.isOpen();
}

/// Overwrite part of an asset that must already exist.
///
/// - `handle`: The node the operation runs against.
/// - `request`: The bytes to lay down, where to start, how much of them to use,
///   and any per-call overrides.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_write(handle: ?*NodeHandle, request: ?*const WriteRequest, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const parameters = request orelse return .invalidState;
    const call = begin(handle, context, completion, parameters.options) catch |err| return beginCode(err);
    const payload = call.context.adopt(parameters.slice()) orelse {
        call.abandon();
        return .outOfMemory;
    };
    call.submit(mod.Node.write, .{ payload, parameters.offset, parameters.writeLength() }, Bridge.empty);
    return .ok;
}

/// Append to an asset that must already exist.
///
/// - `handle`: The node the operation runs against.
/// - `request`: The bytes to append, and any per-call overrides.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_append(handle: ?*NodeHandle, request: ?*const WriteRequest, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const parameters = request orelse return .invalidState;
    const call = begin(handle, context, completion, parameters.options) catch |err| return beginCode(err);
    const payload = call.context.adopt(parameters.slice()) orelse {
        call.abandon();
        return .outOfMemory;
    };
    call.submit(mod.Node.append, .{payload}, Bridge.empty);
    return .ok;
}

/// Shrink an asset. Never extends.
///
/// - `handle`: The node the operation runs against.
/// - `length`: The size to shrink to.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_truncate(handle: ?*NodeHandle, length: u64, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    call.submit(mod.Node.truncate, .{length}, Bridge.empty);
    return .ok;
}

/// Commit a staged replacement, or flush the asset when none is staged.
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
export fn inferise_storage_save(handle: ?*NodeHandle, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    call.submit(mod.Node.save, .{}, Bridge.empty);
    return .ok;
}

/// Delete an asset, failing if it is not there.
///
/// - `handle`: The node the operation runs against.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_remove(handle: ?*NodeHandle, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    call.submit(mod.Node.remove, .{}, Bridge.empty);
    return .ok;
}

/// Report whether anything exists at the address.
///
/// - `handle`: The node the operation runs against.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_exists(handle: ?*NodeHandle, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    call.submit(mod.Node.exists, .{}, Bridge.boolean);
    return .ok;
}

/// Report whether the asset is present but holds no bytes.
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
export fn inferise_storage_is_empty(handle: ?*NodeHandle, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    call.submit(mod.Node.isEmpty, .{}, Bridge.boolean);
    return .ok;
}

/// Populate the node's attributes in place.
///
/// - `handle`: The node the operation runs against.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_fetch_attributes(handle: ?*NodeHandle, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) catch |err| return beginCode(err);
    call.submit(mod.Node.fetchAttributes, .{}, Bridge.empty);
    return .ok;
}

/// Stream a read into the caller's chunk callback.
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
export fn inferise_storage_stream(handle: ?*NodeHandle, request: ?*const ReadRequest, chunk: ?Chunk, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const parameters = request orelse return .invalidState;
    const sink = chunk orelse return .invalidState;
    const call = begin(handle, context, completion, parameters.options) catch |err| return beginCode(err);

    call.context.chunk = sink;
    call.submit(mod.Node.streamTo, .{ &call.context.writer, parameters.range() }, Bridge.empty);
    return .ok;
}

// -----------------------------------------------------------------------------
// Enumeration
//
// Pull-based rather than completion-based: the consumer decides when to advance.
// `next` performs I/O on disk-backed walks, so drive it from a task rather than a
// latency-sensitive thread.

/// Open a walk over every asset beneath the address.
///
/// - `handle`: The directory whose contents are walked.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `out`: Where the open walk is written; the caller must close it.
/// - Returns: `ok`, or the code for why the walk could not be opened.
export fn inferise_storage_enumerate_open(handle: ?*NodeHandle, options: ?*const Options, out: ?**IteratorHandle) ErrorCode {
    const node = handle orelse return .invalidState;
    if (acquireRuntime() == null) return .invalidState;
    defer releaseRuntime();
    const out_iterator = out orelse return .invalidState;

    const allocator = Runtime.allocator();
    const iterator = allocator.create(IteratorHandle) catch return .outOfMemory;
    iterator.* = openWalk(node, options) catch |err| {
        allocator.destroy(iterator);
        return ErrorCode.from(err);
    };
    out_iterator.* = iterator;
    return .ok;
}

/// Advance the walk. Sets `length` to zero and returns `ok` when exhausted.
///
/// The URL is borrowed until the next call to `next` or `close`.
///
/// - `handle`: The walk to advance.
/// - `url`: Where the next URL's bytes are written, or null once exhausted.
/// - `length`: Where that URL's byte count is written.
/// - Returns: `ok`, or the code for why the walk could not advance.
export fn inferise_storage_enumerate_next(handle: ?*IteratorHandle, url: ?*?[*]const u8, length: ?*usize) ErrorCode {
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

/// Release the walk. Required even on an abandoned walk — a disk-backed iterator
/// holds an open directory handle.
///
/// Deliberately independent of the library's initialisation state, on the same
/// terms as `inferise_storage_node_free`: refusing to close after
/// `inferise_storage_deinit` would leak the directory handle, not protect it.
///
/// - `handle`: The walk to release.
export fn inferise_storage_enumerate_close(handle: ?*IteratorHandle) void {
    const iterator = handle orelse return;
    iterator.close();
    Runtime.allocator().destroy(iterator);
}

// -----------------------------------------------------------------------------
// Request payloads

/// Parameters for `read`, kept in a struct so the C signature stays readable.
pub const ReadRequest = extern struct {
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
    fn range(self: *const ReadRequest) mod.Range {
        return .{
            .offset = self.offset,
            .length = if (self.has_length) self.length else mod.Range.unlimited,
        };
    }
};

/// Parameters for `open`, `write`, and `append`.
pub const WriteRequest = extern struct {
    bytes: ?[*]const u8 = null,
    length: usize = 0,
    offset: u64 = 0,
    /// How many bytes of `bytes` to lay down; `has_limit` false means all of them.
    limit: u64 = 0,
    has_limit: bool = false,
    /// `open` only: the content type to record, or null to infer it from the URL.
    content_type: ?[*:0]const u8 = null,
    options: ?*const Options = null,

    /// The bytes this request carries.
    ///
    /// Rebuilds a slice from the pointer-and-length pair C has to pass separately,
    /// and yields an empty slice for a null pointer so a bodyless call is ordinary
    /// rather than a special case.
    /// - Returns: The bytes the request carries, empty when it carries none.
    fn slice(self: *const WriteRequest) []const u8 {
        const pointer = self.bytes orelse return &.{};
        return pointer[0..self.length];
    }

    /// Convert this request's cap into the byte layer's terms.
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
    node: *NodeHandle,
    context: *CallContext,

    /// Submit `method` against this call's node, and let go of the runtime.
    ///
    /// Per-call overrides are written onto the node's own backend by `begin`, not
    /// routed to a separate instance: a node owns its backend, so there is nothing
    /// shared for two calls to race over, and an override that persists is what lets
    /// a session span several calls.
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
        const Payload = @typeInfo(@typeInfo(@TypeOf(bridge)).@"fn".params[1].type.?).error_union.payload;
        const completion: mod.Completion(Payload) = .{ .context = self.context, .function = bridge };
        self.current.node_async.submit(
            operation,
            .{self.node} ++ extra,
            completion,
        );
    }

    /// Drop a call that will never be submitted, releasing everything `begin` took.
    ///
    /// No callback fires for an abandoned call — the entry point reports the failure
    /// through its return code instead.
    fn abandon(self: Self) void {
        self.context.release();
        releaseRuntime();
    }
};

/// Validate the library state and the caller's arguments, and allocate the
/// per-call context the completion bridge unwraps.
///
/// - `handle`: The caller's node handle.
/// - `user`: The caller's opaque context.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - Returns: The validated call, or null when the library is uninitialised or an argument is missing.
fn begin(handle: ?*NodeHandle, user: ?*anyopaque, completion: ?Completion, options: ?*const Options) BeginError!Call {
    const current = acquireRuntime() orelse return BeginError.Uninitialised;
    // Every failure below hands the runtime straight back; a success passes it to
    // the returned `Call`, which releases it in `submit` or `abandon`.
    errdefer releaseRuntime();
    const node = handle orelse return BeginError.Uninitialised;
    const callback = completion orelse return BeginError.Uninitialised;
    applyOverrides(node, options) catch return BeginError.NoMemory;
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

/// The code a C caller sees when a call could not be started.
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

/// Write this call's overrides onto the node's own backend.
///
/// Safe because the backend belongs to this node alone: two calls carrying
/// different roots touch different backends and cannot interfere. The values are
/// copied, so they outlive the call — which a session needs, spanning as it does an
/// `open`, several appends, and a `save`.
///
/// - `node`: The node whose backend is configured.
/// - `options`: Per-call overrides, or null to leave the backend as it is.
fn applyOverrides(node: *NodeHandle, options: ?*const Options) mod.StorageError!void {
    const config = options orelse return;
    const backend = &node.backend;
    switch (backend.*) {
        .container => |*container| {
            if (config.container_root) |root| try container.setRoot(std.mem.span(root));
        },
        .bundle => |*bundle| {
            if (config.bundle_path) |path| try bundle.setDefaultBundlePath(std.mem.span(path));
        },
        else => {},
    }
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
    /// Buffer backing `writer`.
    writer_buffer: [ChunkSink.buffer_size]u8,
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

    /// Allocate a context for one operation, or null when allocation fails.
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
            // SAFETY: scratch the sink fills before anything reads it.
            .writer_buffer = undefined,
            // SAFETY: rebound on the next line, which is the first point at which
            // the buffer it must borrow has a stable address.
            .writer = undefined,
        };
        context.writer = .{ .vtable = &ChunkSink.vtable, .buffer = &context.writer_buffer };

        // Overrides are not held here: `begin` writes them onto the node's own
        // backend, which is what lets them outlive a single call.
        _ = options;
        return context;
    }

    /// Take an owned copy of the caller's write payload.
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

    /// Take an owned copy of the caller's key, or null when allocation fails.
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

    /// Free the context and everything it owns.
    ///
    /// The single release point for a call's allocations, so an operation that is
    /// abandoned before submission leaks nothing that one which ran would not.
    fn release(self: *Self) void {
        const allocator = self.allocator;
        if (self.payload) |bytes| allocator.free(bytes);
        if (self.key) |text| allocator.free(text);
        allocator.destroy(self);
    }

    /// Deliver `payload` and release the context.
    ///
    /// Ends the call in one step so the completion cannot fire twice and the
    /// context cannot outlive it.
    ///
    /// - `payload`: The result to deliver.
    fn finish(self: *Self, payload: *const Result) void {
        const completion = self.completion;
        const user = self.user;
        self.release();
        completion(user, payload);
    }

    /// Recover the context a completion was handed.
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

    /// Hand buffered and pending bytes to the chunk callback.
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

    /// Complete an operation that produced bytes.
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

    /// Complete an operation that produced no value.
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

    /// Complete a best-effort operation that produced a document, or nothing.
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

    /// Complete an operation that answered a question.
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
};

/// Open a walk, honouring any per-call override.
///
/// Split from the exported entry point so the failure paths can release the
/// runtime exactly once, which an `errdefer` in a function returning a plain code
/// could not do.
///
/// - `node`: The directory whose contents are walked.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - Returns: An open walk; the caller must close it.
fn openWalk(node: *NodeHandle, options: ?*const Options) mod.StorageError!IteratorHandle {
    // Written onto the node's own backend, exactly as `begin` does for the
    // submitted operations — there is no shared state left to avoid touching.
    try applyOverrides(node, options);
    return node.enumerate();
}

/// Copy an optional C string.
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

/// Expose an attribute string to C, borrowed for the node's lifetime.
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
    const fields = @typeInfo(mod.StorageError).error_set.?;
    inline for (fields) |field| {
        const err = @field(mod.StorageError, field.name);
        try std.testing.expect(ErrorCode.from(err) != .ok);
    }
    try std.testing.expectEqual(12, fields.len);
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
