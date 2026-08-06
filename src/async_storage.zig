const std = @import("std");
const log = std.log.scoped(.zigstorage_async_storage);
const mod = @import("module.zig");

/// What a caller is told when an operation finishes.
///
/// Generic over the operation's result so the callback keeps the byte layer's
/// typed error set rather than degrading to codes — that degradation happens once,
/// at the C boundary, and never inside Zig.
///
/// - `T`: The operation's result type.
/// - Returns: The completion type for that result.
pub fn Completion(comptime T: type) type {
    return struct {
        const Self = @This();

        /// Passed back untouched. The library never dereferences it.
        context: ?*anyopaque = null,

        /// Invoked exactly once, on whichever thread ran the operation.
        function: *const fn (context: ?*anyopaque, result: mod.StorageError!T) void,

        /// Deliver `result` to the caller's callback.
        ///
        /// - `result`: The outcome to hand back.
        fn invoke(self: Self, result: mod.StorageError!T) void {
            self.function(self.context, result);
        }
    };
}

/// A completion-callback face over `Storage`.
///
/// `Storage` is already asynchronous — Zig 0.16 has no function colouring, so any
/// call can be dispatched with `io.concurrent` and awaited as a `Future`. This
/// type exists for callers who cannot await: a C host, or any runtime that is
/// driven by completions rather than by structured concurrency.
///
/// It is an **adapter, not a second implementation**. Every operation forwards to
/// the identical `Storage` method, so there is exactly one implementation of each
/// behaviour and the conformance suite covers both faces at once.
///
/// Two contracts the caller must honour:
///
///  * **Arguments must outlive the call.** The node, and any byte slice handed to
///    `create`/`write`/`append`, are borrowed until the callback fires.
///  * **The callback may run before submission returns.** `io.concurrent` can
///    report `ConcurrencyUnavailable` when the `Io` implementation cannot spawn;
///    rather than fail the operation, it then runs inline and completes before the
///    submitting call returns.
pub const AsyncStorage = struct {
    const Self = @This();

    storage: *mod.Storage,
    /// Owns the in-flight tasks. A group rather than per-call futures, because a
    /// completion-callback API has nobody to hold a `Future` — the group is what
    /// makes the resources releasable at shutdown.
    group: std.Io.Group = .init,

    /// Create a callback face over `storage`.
    ///
    /// - `storage`: The storage the operation goes through.
    /// - Returns: The initialised value.
    pub fn init(storage: *mod.Storage) Self {
        return .{ .storage = storage };
    }

    /// Wait for every in-flight operation, then release the group.
    ///
    /// Callbacks for outstanding work still fire, so the caller's contexts must
    /// remain valid until this returns.
    pub fn deinit(self: *Self) void {
        self.group.await(self.storage.io) catch {
            // Cancellation during shutdown is the expected way out, not a fault.
            self.group.cancel(self.storage.io);
        };
    }

    /// Cancel every in-flight operation and wait for them to unwind.
    pub fn cancelAll(self: *Self) void {
        self.group.cancel(self.storage.io);
    }

    /// Read up to `range` bytes, delivering them to `completion`.
    ///
    /// - `node`: The asset to read.
    /// - `range`: The byte range to read; defaults to the whole asset.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn read(self: *Self, node: *mod.Node, range: mod.Range, completion: Completion([]u8)) void {
        self.submit(mod.Node.read, .{ node, self.storage, range }, completion);
    }

    /// Write up to `range` bytes into `writer`, reporting the outcome to `completion`.
    ///
    /// - `node`: The asset to stream.
    /// - `writer`: Where the bytes are written.
    /// - `range`: The byte range to stream; defaults to the whole asset.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn streamTo(self: *Self, node: *mod.Node, writer: *std.Io.Writer, range: mod.Range, completion: Completion(void)) void {
        self.submit(mod.Node.streamTo, .{ node, self.storage, writer, range }, completion);
    }

    /// Write an asset whole, replacing whatever was there, reporting the outcome
    /// to `completion`.
    ///
    /// - `node`: The asset to write.
    /// - `bytes`: The contents to store.
    /// - `fsync`: Whether the contents must reach the storage medium before the
    ///   completion reports success.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn create(self: *Self, node: *mod.Node, bytes: []const u8, fsync: bool, completion: Completion(void)) void {
        self.submit(mod.Node.create, .{ node, self.storage, bytes, fsync }, completion);
    }

    /// Write an asset from a stream, reporting the outcome to `completion`.
    ///
    /// - `node`: The asset to write.
    /// - `reader`: Where the contents come from; drained to end of stream.
    /// - `fsync`: Whether the contents must reach the storage medium before the
    ///   completion reports success.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn createFrom(self: *Self, node: *mod.Node, reader: *std.Io.Reader, fsync: bool, completion: Completion(void)) void {
        self.submit(mod.Node.createFrom, .{ node, self.storage, reader, fsync }, completion);
    }

    /// Overwrite part of an existing asset, reporting the outcome to `completion`.
    ///
    /// - `node`: The asset to overwrite.
    /// - `bytes`: The contents to lay down.
    /// - `offset`: Where the overwrite starts.
    /// - `length`: How much of `bytes` to use.
    /// - `fsync`: Whether the bytes must reach the storage medium before the
    ///   completion reports success.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn write(self: *Self, node: *mod.Node, bytes: []const u8, offset: u64, length: mod.RangeLength, fsync: bool, completion: Completion(void)) void {
        self.submit(mod.Node.write, .{ node, self.storage, bytes, offset, length, fsync }, completion);
    }

    /// Append to an existing asset, reporting the outcome to `completion`.
    ///
    /// - `node`: The asset to extend.
    /// - `bytes`: The bytes to append.
    /// - `fsync`: Whether the bytes must reach the storage medium before the
    ///   completion reports success.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn append(self: *Self, node: *mod.Node, bytes: []const u8, fsync: bool, completion: Completion(void)) void {
        self.submit(mod.Node.append, .{ node, self.storage, bytes, fsync }, completion);
    }

    /// Shrink an asset, reporting the outcome to `completion`.
    ///
    /// - `node`: The asset to shrink.
    /// - `length`: The size to shrink to.
    /// - `fsync`: Whether the new size must reach the storage medium before the
    ///   completion reports success.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn truncate(self: *Self, node: *mod.Node, length: u64, fsync: bool, completion: Completion(void)) void {
        self.submit(mod.Node.truncate, .{ node, self.storage, length, fsync }, completion);
    }

    /// Flush an asset to the storage medium, reporting the outcome to `completion`.
    ///
    /// - `node`: The asset to flush.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn sync(self: *Self, node: *mod.Node, completion: Completion(void)) void {
        self.submit(mod.Node.sync, .{ node, self.storage }, completion);
    }

    /// Open a walk beneath the address, delivering the iterator to `completion`.
    ///
    /// - `node`: The directory whose contents are walked.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn enumerate(self: *Self, node: *mod.Node, completion: Completion(mod.StorageIterator)) void {
        self.submit(mod.Node.enumerate, .{ node, self.storage }, completion);
    }

    /// Populate the node's attributes, reporting the outcome to `completion`.
    ///
    /// - `node`: The asset whose attributes are filled in.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn fetchAttributes(self: *Self, node: *mod.Node, completion: Completion(void)) void {
        self.submit(mod.Node.fetchAttributes, .{ node, self.storage }, completion);
    }

    /// Delete an asset, reporting the outcome to `completion`.
    ///
    /// - `node`: The asset to delete.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn remove(self: *Self, node: *mod.Node, completion: Completion(void)) void {
        self.submit(mod.Node.remove, .{ node, self.storage }, completion);
    }

    /// Report whether anything exists at the address, through `completion`.
    ///
    /// - `node`: The asset or directory to test for.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn exists(self: *Self, node: *mod.Node, completion: Completion(bool)) void {
        self.submit(mod.Node.exists, .{ node, self.storage }, completion);
    }

    /// Dispatch `operation` and complete through `completion`.
    ///
    /// The callback is invoked from inside the spawned task, not by awaiting from
    /// here — awaiting would make the submission synchronous and defeat the point.
    ///
    /// Public because a caller may need to target something other than the shared
    /// `Storage` — the C-FFI dispatches to per-call backend instances this way,
    /// which is what keeps per-instance configuration off shared state.
    ///
    /// - `operation`: Name of the rejected operation, for the diagnostic.
    /// - `args`: Arguments to call it with.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn submit(self: *Self, comptime operation: anytype, args: std.meta.ArgsTuple(@TypeOf(operation)), completion: anytype) void {
        const Task = struct {
            /// Run the operation and report its outcome.
            ///
            /// - `task_args`: Arguments to call the operation with.
            /// - `task_completion`: Invoked exactly once with the outcome.
            fn run(task_args: @TypeOf(args), task_completion: @TypeOf(completion)) void {
                task_completion.invoke(@call(.auto, operation, task_args));
            }
        };

        self.group.concurrent(self.storage.io, Task.run, .{ args, completion }) catch |err| {
            // The Io implementation cannot spawn — a single-threaded instance, or
            // exhausted resources. Running inline keeps the operation correct at
            // the cost of completing before this call returns, which is the
            // documented fallback rather than a silent failure.
            log.debug("{s}:{d} :: running inline [{t}]", .{ @src().file, @src().line, err });
            Task.run(args, completion);
        };
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

/// Collects a single completion so a test can assert on it after the fact.
///
/// - `T`: The result type being recorded.
/// - Returns: A recorder for that result type.
fn Recorder(comptime T: type) type {
    return struct {
        const Self = @This();

        called: bool = false,
        result: mod.StorageError!T = undefined,

        /// A completion that records into this recorder.
        ///
        /// - Returns: A completion bound to this recorder.
        fn completion(self: *Self) Completion(T) {
            return .{ .context = self, .function = Self.receive };
        }

        /// Record one completion for the test to assert on.
        ///
        /// - `context`: The recorder, passed back untouched.
        /// - `result`: The outcome to record.
        fn receive(context: ?*anyopaque, result: mod.StorageError!T) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
            self.called = true;
            self.result = result;
        }
    };
}

test "async storage completes a read" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    var node = try storage.url("memory:///async.txt");
    defer node.deinit();
    try node.create(&storage, "payload", false);

    var async_storage = mod.AsyncStorage.init(&storage);
    var recorder: Recorder([]u8) = .{};
    async_storage.read(&node, .all, recorder.completion());
    async_storage.deinit();

    try std.testing.expect(recorder.called);
    const bytes = try recorder.result;
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("payload", bytes);
}

test "async storage reports failures through the callback" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    var node = try storage.url("memory:///missing.txt");
    defer node.deinit();

    var async_storage = mod.AsyncStorage.init(&storage);
    var recorder: Recorder([]u8) = .{};
    async_storage.read(&node, .all, recorder.completion());
    async_storage.deinit();

    // The typed error survives the callback rather than degrading to a code.
    try std.testing.expect(recorder.called);
    try std.testing.expectError(mod.StorageError.NotFound, recorder.result);
}

test "async storage completes a write and an exists check" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    var node = try storage.url("memory:///async-write.bin");
    defer node.deinit();

    var async_storage = mod.AsyncStorage.init(&storage);

    var created: Recorder(void) = .{};
    async_storage.create(&node, "abc", false, created.completion());

    var present: Recorder(bool) = .{};
    async_storage.exists(&node, present.completion());

    async_storage.deinit();

    try created.result;
    try std.testing.expect(try present.result);
}

test "async storage runs many operations concurrently" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    var async_storage = mod.AsyncStorage.init(&storage);

    const count = 32;
    var nodes: [count]mod.Node = undefined;
    var recorders: [count]Recorder(void) = @splat(.{});
    var urls: [count][32]u8 = undefined;

    for (&nodes, &urls, 0..) |*node, *url, index| {
        const text = try std.fmt.bufPrint(url, "memory:///bulk/{d}.bin", .{index});
        node.* = try mod.Node.init(allocator, text);
    }
    defer for (&nodes) |*node| node.deinit();

    for (&nodes, &recorders) |*node, *recorder| {
        async_storage.create(node, "x", false, recorder.completion());
    }
    // Draining the group is what guarantees every callback has fired.
    async_storage.deinit();

    for (&recorders) |*recorder| {
        try std.testing.expect(recorder.called);
        try recorder.result;
    }
}

test "async storage shares state with the synchronous face" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    var node = try storage.url("memory:///shared-face.bin");
    defer node.deinit();

    var async_storage = mod.AsyncStorage.init(&storage);
    var recorder: Recorder(void) = .{};
    async_storage.create(&node, "written asynchronously", false, recorder.completion());
    async_storage.deinit();
    try recorder.result;

    // One implementation, two faces: the synchronous read sees the async write.
    const bytes = try node.read(&storage, .all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("written asynchronously", bytes);
}

test "async storage keeps concurrent reads separate" {
    const allocator = std.testing.allocator;
    var storage = mod.Storage.init(allocator, std.testing.io, .{ .block = .empty });
    defer storage.deinit();

    const count = 24;
    var nodes: [count]mod.Node = undefined;
    var urls: [count][48]u8 = undefined;
    var bodies: [count][8]u8 = undefined;

    for (&nodes, &urls, &bodies, 0..) |*node, *url, *body, index| {
        const text = try std.fmt.bufPrint(url, "memory:///race/{d}.bin", .{index});
        node.* = try mod.Node.init(allocator, text);
        // `bufPrint` does not terminate, so the returned slice is the payload —
        // the buffer's remaining bytes are undefined.
        const payload = try std.fmt.bufPrint(body, "{d}", .{index});
        try node.create(&storage, payload, false);
    }
    defer for (&nodes) |*node| node.deinit();

    var async_storage = mod.AsyncStorage.init(&storage);
    var recorders: [count]Recorder([]u8) = @splat(.{});
    for (&nodes, &recorders) |*node, *recorder| {
        async_storage.read(node, .all, recorder.completion());
    }
    async_storage.deinit();

    // Each read must return its own asset's bytes, not a neighbour's.
    for (&recorders, 0..) |*recorder, index| {
        const bytes = try recorder.result;
        defer allocator.free(bytes);
        var expected: [8]u8 = undefined;
        const text = try std.fmt.bufPrint(&expected, "{d}", .{index});
        try std.testing.expectEqualStrings(text, bytes);
    }
}
