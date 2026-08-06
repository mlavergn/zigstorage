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
    /// on the operation: `create` leaves the previous contents in place, while the
    /// in-place mutations have already landed.
    notDurable = 13,

    /// The code a C caller sees for `err`.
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
    /// Overrides the `Application Support` base directory for `container://`.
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

/// Everything the library owns for the life of the process.
///
/// The FFI cannot take an `Io` in its signatures, so it owns one. Deliberately
/// **not** `Io.Threaded.global_single_threaded`, which ZIGMIGRATE suggests for FFI
/// boundaries: that instance supports neither concurrency nor cancellation, and
/// this library's contract is thread-safe. A real threaded instance is what lets
/// `AsyncStorage` dispatch concurrently instead of silently running everything
/// inline.
const Runtime = struct {
    const Self = @This();

    threaded: std.Io.Threaded,
    storage: mod.Storage,
    async_storage: mod.AsyncStorage,
    /// Owned copies of the process-wide defaults, if any were supplied.
    container_root: ?[]const u8 = null,
    bundle_path: ?[]const u8 = null,
    /// Where streamed chunks go, when this call is a stream.
    chunk: ?Chunk = null,
    /// Buffer backing `writer`.
    writer_buffer: [ChunkSink.buffer_size]u8 = undefined,
    /// The sink handed to the byte layer for a streamed read.
    writer: std.Io.Writer = undefined,
    /// Owned copy of the caller's write payload.
    ///
    /// The operation runs after submission returns, so borrowing the caller's
    /// buffer would be a use-after-free the moment a Swift `withUnsafeBytes`
    /// scope closed. Copying here makes the C contract "valid for the call"
    /// rather than "valid until the callback", which is the difference between an
    /// API that is easy to use correctly and one that is not.
    payload: ?[]const u8 = null,

    /// The allocator every library allocation comes from.
    /// - Returns: The allocator every library allocation comes from.
    fn allocator(self: *Self) std.mem.Allocator {
        _ = self;
        // Thread-safe by construction, which the FFI's concurrency contract needs.
        return std.heap.smp_allocator;
    }
};

/// The process-global runtime.
///
/// Guarded only for init and deinit; once initialised, `Storage` is internally
/// thread-safe and callers go straight to it. `std.Thread.Mutex` no longer exists
/// in 0.16 and `Io.Mutex` needs an `Io` that does not exist yet at init time, so
/// this is a plain atomic flag — held across a handful of instructions, never
/// across I/O.
var runtime: ?*Runtime = null;
var runtime_guard: std.atomic.Value(bool) = .init(false);

/// Take the runtime guard.
fn lockRuntime() void {
    while (runtime_guard.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

/// Release the runtime guard.
fn unlockRuntime() void {
    runtime_guard.store(false, .release);
}

/// A node handle as C sees it.
const NodeHandle = mod.Node;

/// An open walk as C sees it.
const IteratorHandle = mod.StorageIterator;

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

    const allocator = std.heap.smp_allocator;
    const created = allocator.create(Runtime) catch return .outOfMemory;
    errdefer allocator.destroy(created);

    created.* = .{
        .threaded = .init(allocator, .{}),
        .storage = undefined,
        .async_storage = undefined,
    };
    if (options) |config| {
        created.container_root = dupeOptional(allocator, config.container_root) catch
            return .outOfMemory;
        created.bundle_path = dupeOptional(allocator, config.bundle_path) catch
            return .outOfMemory;
    }

    // The environment is unavailable through `Io`, so `container://` resolves from
    // an explicit root: the process default set here, or a per-call override.
    created.storage = .init(allocator, created.threaded.io(), .{ .block = .empty });
    created.async_storage = .init(&created.storage);
    if (created.container_root) |root| created.storage.container.root = root;
    if (created.bundle_path) |path| created.storage.bundle.default_bundle_path = path;

    runtime = created;
    return .ok;
}

/// Wait for in-flight work, then release everything the library owns.
export fn inferise_storage_deinit() void {
    lockRuntime();
    defer unlockRuntime();
    const current = runtime orelse return;
    runtime = null;

    const allocator = std.heap.smp_allocator;
    current.async_storage.deinit();
    current.storage.deinit();
    if (current.container_root) |root| allocator.free(root);
    if (current.bundle_path) |path| allocator.free(path);
    current.threaded.deinit();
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
    const allocator = std.heap.smp_allocator;
    allocator.free(@constCast(pointer[0..length]));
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
    const current = runtime orelse return null;
    const text = url orelse return null;

    const allocator = current.allocator();
    const node = allocator.create(NodeHandle) catch return null;
    node.* = mod.Node.init(allocator, std.mem.span(text)) catch {
        allocator.destroy(node);
        return null;
    };
    return node;
}

/// Release a node handle. Null is accepted and does nothing.
///
/// - `handle`: The node to release.
export fn inferise_storage_node_free(handle: ?*NodeHandle) void {
    const node = handle orelse return;
    const current = runtime orelse return;
    node.deinit();
    current.allocator().destroy(node);
}

/// The node's URL, borrowed for the node's lifetime.
///
/// - `handle`: The node whose URL is wanted.
/// - `length`: Set to the URL's byte count, or null when the caller does not want it.
/// - Returns: The URL bytes, or null when the handle is null.
export fn inferise_storage_node_url(handle: ?*NodeHandle, length: ?*usize) ?[*]const u8 {
    const node = handle orelse return null;
    if (length) |out| out.* = node.url.len;
    return node.url.ptr;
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
    const call = begin(handle, context, completion, parameters.options) orelse return .invalidState;
    call.submit("read", .{parameters.range()}, Bridge.bytes);
    return .ok;
}

/// Write an asset whole.
///
/// - `handle`: The node the operation runs against.
/// - `request`: The bytes to store, the content type, and any per-call overrides.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_create(handle: ?*NodeHandle, request: ?*const WriteRequest, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const parameters = request orelse return .invalidState;
    const node = handle orelse return .invalidState;
    // Record the caller's content type before submitting: the backend reads it
    // off the node when it stores the asset.
    if (parameters.content_type) |text| {
        node.setContentType(std.mem.span(text)) catch return .outOfMemory;
    }

    const call = begin(handle, context, completion, parameters.options) orelse return .invalidState;
    const payload = call.context.adopt(parameters.slice()) orelse {
        call.context.release();
        return .outOfMemory;
    };
    call.submit("create", .{ payload, parameters.fsync }, Bridge.empty);
    return .ok;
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
    const call = begin(handle, context, completion, parameters.options) orelse return .invalidState;
    const payload = call.context.adopt(parameters.slice()) orelse {
        call.context.release();
        return .outOfMemory;
    };
    call.submit("write", .{ payload, parameters.offset, parameters.writeLength(), parameters.fsync }, Bridge.empty);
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
    const call = begin(handle, context, completion, parameters.options) orelse return .invalidState;
    const payload = call.context.adopt(parameters.slice()) orelse {
        call.context.release();
        return .outOfMemory;
    };
    call.submit("append", .{ payload, parameters.fsync }, Bridge.empty);
    return .ok;
}

/// Shrink an asset. Never extends.
///
/// - `handle`: The node the operation runs against.
/// - `length`: The size to shrink to.
/// - `fsync`: Whether the new size must reach the storage medium before the
///   callback reports success.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_truncate(handle: ?*NodeHandle, length: u64, fsync: bool, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) orelse return .invalidState;
    call.submit("truncate", .{ length, fsync }, Bridge.empty);
    return .ok;
}

/// Flush an asset's contents to the storage medium.
///
/// Writes nothing; makes writes that already landed durable. `memory://` and
/// `bundle://` succeed without doing anything.
///
/// - `handle`: The node the operation runs against.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - `context`: The caller's opaque context, passed back untouched.
/// - `completion`: Invoked exactly once when the operation finishes.
/// - Returns: `ok` once the operation is submitted, or the code for why it was not.
export fn inferise_storage_sync(handle: ?*NodeHandle, options: ?*const Options, context: ?*anyopaque, completion: ?Completion) ErrorCode {
    const call = begin(handle, context, completion, options) orelse return .invalidState;
    call.submit("sync", .{}, Bridge.empty);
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
    const call = begin(handle, context, completion, options) orelse return .invalidState;
    call.submit("remove", .{}, Bridge.empty);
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
    const call = begin(handle, context, completion, options) orelse return .invalidState;
    call.submit("exists", .{}, Bridge.boolean);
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
    const call = begin(handle, context, completion, options) orelse return .invalidState;
    call.submit("fetchAttributes", .{}, Bridge.empty);
    return .ok;
}

/// Stream a read into the caller's chunk callback.
///
/// Unlike `read`, the asset is never held whole, and the result cannot be torn by
/// a concurrent writer.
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
    const call = begin(handle, context, completion, parameters.options) orelse return .invalidState;

    call.context.chunk = sink;
    call.submit("streamTo", .{ &call.context.writer, parameters.range() }, Bridge.empty);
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
    const current = runtime orelse return .invalidState;
    const out_iterator = out orelse return .invalidState;

    const allocator = current.allocator();
    const iterator = allocator.create(IteratorHandle) catch return .outOfMemory;
    iterator.* = openWalk(current, node, options) catch |err| {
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
/// - `handle`: The walk to release.
export fn inferise_storage_enumerate_close(handle: ?*IteratorHandle) void {
    const iterator = handle orelse return;
    const current = runtime orelse return;
    iterator.close();
    current.allocator().destroy(iterator);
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
    /// - Returns: The request's range.
    fn range(self: *const ReadRequest) mod.Range {
        return .{
            .offset = self.offset,
            .length = if (self.has_length) .{ .bytes = self.length } else .unlimited,
        };
    }
};

/// Parameters for `create`, `write`, and `append`.
pub const WriteRequest = extern struct {
    bytes: ?[*]const u8 = null,
    length: usize = 0,
    offset: u64 = 0,
    /// How many bytes of `bytes` to lay down; `has_limit` false means all of them.
    limit: u64 = 0,
    has_limit: bool = false,
    /// `create` only: the content type to record, or null to infer it from the URL.
    content_type: ?[*:0]const u8 = null,
    options: ?*const Options = null,
    /// Whether the bytes must reach the storage medium before the callback
    /// reports success. False keeps the pre-1.2.0 behaviour, so a zeroed struct
    /// behaves as it always did.
    fsync: bool = false,

    /// The bytes this request carries.
    /// - Returns: The bytes the request carries, empty when it carries none.
    fn slice(self: *const WriteRequest) []const u8 {
        const pointer = self.bytes orelse return &.{};
        return pointer[0..self.length];
    }

    /// The write cap, in the byte layer's terms.
    /// - Returns: The write cap.
    fn writeLength(self: *const WriteRequest) mod.RangeLength {
        return if (self.has_limit) .{ .bytes = self.limit } else .unlimited;
    }
};

/// Delivers one chunk of a streamed read. Bytes are borrowed for the call only.
pub const Chunk = *const fn (context: ?*anyopaque, bytes: ?[*]const u8, length: usize) callconv(.c) void;

// -----------------------------------------------------------------------------
// Internals

/// The validated pieces every operation needs.
const Call = struct {
    const Self = @This();

    current: *Runtime,
    node: *NodeHandle,
    context: *CallContext,

    /// Submit `method` to whichever backend this call should use.
    ///
    /// An override routes to the per-call backend instance; otherwise the shared
    /// `Storage` router handles it. Backend methods take `io` explicitly while
    /// `Storage` holds it as a field, which is why the argument tuples differ.
    ///
    /// - `method`: Name of the backend method to invoke.
    /// - `extra`: Arguments beyond the receiver and the node.
    /// - `bridge`: Completion bridge matching this operation's result type.
    fn submit(self: Self, comptime method: []const u8, extra: anytype, comptime bridge: anytype) void {
        const io = self.current.storage.io;
        // The bridge's result type names the operation's payload, so the typed
        // completion is derived rather than restated per call site.
        const Payload = @typeInfo(@typeInfo(@TypeOf(bridge)).@"fn".params[1].type.?).error_union.payload;
        const completion: mod.Completion(Payload) = .{ .context = self.context, .function = bridge };
        const scheme = self.node.scheme();

        if (scheme == .container) {
            if (self.context.container) |*backend| {
                return self.current.async_storage.submit(
                    @field(mod.ContainerBackend, method),
                    .{ backend, io, self.node } ++ extra,
                    completion,
                );
            }
        }
        if (scheme == .bundle) {
            if (self.context.bundle) |*backend| {
                return self.current.async_storage.submit(
                    @field(mod.BundleBackend, method),
                    .{ backend, io, self.node } ++ extra,
                    completion,
                );
            }
        }
        return self.current.async_storage.submit(
            @field(mod.Node, method),
            .{ self.node, &self.current.storage } ++ extra,
            completion,
        );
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
fn begin(handle: ?*NodeHandle, user: ?*anyopaque, completion: ?Completion, options: ?*const Options) ?Call {
    const current = runtime orelse return null;
    const node = handle orelse return null;
    const callback = completion orelse return null;
    const context = CallContext.create(current, callback, user, options) orelse return null;
    return .{ .current = current, .node = node, .context = context };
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
    /// Per-call backends built from this call's overrides.
    ///
    /// Configuration travels with the call rather than being written onto the
    /// shared backends: two operations carrying different roots would otherwise
    /// race, and with a concurrent `Io` two operations in flight is the normal
    /// case. Both are cheap value structs borrowing the shared file backend.
    container: ?mod.ContainerBackend = null,
    bundle: ?mod.BundleBackend = null,
    /// Owned copies of the override strings.
    ///
    /// The backends hold slices into these, and the operation runs after
    /// submission returns — so borrowing the caller's C strings would be a
    /// use-after-free the moment a Swift `withCString` scope closed.
    container_root: ?[]const u8 = null,
    bundle_path: ?[]const u8 = null,
    /// Where streamed chunks go, when this call is a stream.
    chunk: ?Chunk = null,
    /// Buffer backing `writer`.
    writer_buffer: [ChunkSink.buffer_size]u8 = undefined,
    /// The sink handed to the byte layer for a streamed read.
    writer: std.Io.Writer = undefined,
    /// Owned copy of the caller's write payload.
    ///
    /// The operation runs after submission returns, so borrowing the caller's
    /// buffer would be a use-after-free the moment a Swift `withUnsafeBytes`
    /// scope closed. Copying here makes the C contract "valid for the call"
    /// rather than "valid until the callback", which is the difference between an
    /// API that is easy to use correctly and one that is not.
    payload: ?[]const u8 = null,

    /// Allocate a context for one operation, or null when allocation fails.
    ///
    /// - `current`: The process-global runtime.
    /// - `completion`: Invoked exactly once when the operation finishes.
    /// - `user`: The caller's opaque context.
    /// - `options`: Per-call overrides, or null for the process defaults.
    /// - Returns: The context, or null when allocation fails.
    fn create(current: *Runtime, completion: Completion, user: ?*anyopaque, options: ?*const Options) ?*Self {
        const allocator = current.allocator();
        const context = allocator.create(Self) catch return null;
        context.* = .{ .allocator = allocator, .completion = completion, .user = user };
        context.writer = .{ .vtable = &ChunkSink.vtable, .buffer = &context.writer_buffer };

        if (options) |config| {
            if (config.container_root) |root| {
                context.container_root = allocator.dupe(u8, std.mem.span(root)) catch {
                    context.release();
                    return null;
                };
                context.container = .initRooted(allocator, &current.storage.file, context.container_root.?);
            }
            if (config.bundle_path) |path| {
                context.bundle_path = allocator.dupe(u8, std.mem.span(path)) catch {
                    context.release();
                    return null;
                };
                context.bundle = .initWithBundle(allocator, &current.storage.file, context.bundle_path.?);
            }
        }
        return context;
    }

    /// Take an owned copy of the caller's write payload.
    ///
    /// - `bytes`: The bytes to copy.
    /// - Returns: The owned copy, or null when allocation fails.
    fn adopt(self: *Self, bytes: []const u8) ?[]const u8 {
        const copy = self.allocator.dupe(u8, bytes) catch return null;
        self.payload = copy;
        return copy;
    }

    /// Free the context and everything it owns.
    fn release(self: *Self) void {
        const allocator = self.allocator;
        if (self.container_root) |root| allocator.free(root);
        if (self.bundle_path) |path| allocator.free(path);
        if (self.payload) |bytes| allocator.free(bytes);
        allocator.destroy(self);
    }

    /// Deliver `payload` and release the context.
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

    /// Complete an operation that answered a question.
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

/// Open a walk, honouring any per-call override without touching shared state.
///
/// - `current`: The process-global runtime.
/// - `node`: The directory whose contents are walked.
/// - `options`: Per-call overrides, or null for the process defaults.
/// - Returns: An open walk; the caller must close it.
fn openWalk(current: *Runtime, node: *NodeHandle, options: ?*const Options) mod.StorageError!IteratorHandle {
    const io = current.storage.io;
    const allocator = current.allocator();

    if (options) |config| {
        if (node.scheme() == .container) {
            if (config.container_root) |root| {
                var backend: mod.ContainerBackend = .initRooted(allocator, &current.storage.file, std.mem.span(root));
                return .{ .container = try backend.enumerate(io, node) };
            }
        }
        if (node.scheme() == .bundle) {
            if (config.bundle_path) |path| {
                var backend: mod.BundleBackend = .initWithBundle(allocator, &current.storage.file, std.mem.span(path));
                return .{ .bundle = try backend.enumerate(io, node) };
            }
        }
    }
    return node.enumerate(&current.storage);
}

/// Copy an optional C string.
///
/// - `allocator`: Allocator to draw from.
/// - `text`: The C string to copy, or null.
/// - Returns: An owned copy, or null when `text` was null.
fn dupeOptional(allocator: std.mem.Allocator, text: ?[*:0]const u8) !?[]const u8 {
    const value = text orelse return null;
    return try allocator.dupe(u8, std.mem.span(value));
}

/// Expose an attribute string to C, borrowed for the node's lifetime.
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
    try std.testing.expectEqual(mod.RangeLength.unlimited, whole.range().length);

    const bounded: ReadRequest = .{ .offset = 4, .length = 8, .has_length = true };
    try std.testing.expectEqual(4, bounded.range().offset);
    try std.testing.expectEqual(8, bounded.range().length.bytes);
}

test "ffi write request exposes an empty slice for a null buffer" {
    const empty: WriteRequest = .{};
    try std.testing.expectEqual(0, empty.slice().len);

    const payload = "abc";
    const filled: WriteRequest = .{ .bytes = payload.ptr, .length = payload.len };
    try std.testing.expectEqualStrings("abc", filled.slice());
}
