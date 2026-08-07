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

/// A completion-callback face over `Node`.
///
/// `Node` is already asynchronous — Zig 0.16 has no function colouring, so any
/// call can be dispatched with `io.concurrent` and awaited as a `Future`. This
/// type exists for callers who cannot await: a C host, or any runtime that is
/// driven by completions rather than by structured concurrency.
///
/// It is an **adapter, not a second implementation**. Every operation forwards to
/// the identical `Node` method, so there is exactly one implementation of each
/// behaviour and the conformance suite covers both faces at once.
///
/// The `Io` handed to `init` runs the work; where each operation lands is decided
/// by the node, which owns the backend its scheme names.
///
/// Two contracts the caller must honour:
///
///  * **Arguments must outlive the call.** The node, and any byte slice handed to
///    `write`/`append`, are borrowed until the callback fires.
///  * **The callback may run before submission returns.** `io.concurrent` can
///    report `ConcurrencyUnavailable` when the `Io` implementation cannot spawn;
///    rather than fail the operation, it then runs inline and completes before the
///    submitting call returns.
pub const AsyncStorage = struct {
    const Self = @This();

    /// The `Io` in-flight work runs on. Where each operation lands is the node's
    /// business, not this field's.
    io: std.Io,
    /// Owns the in-flight tasks. A group rather than per-call futures, because a
    /// completion-callback API has nobody to hold a `Future` — the group is what
    /// makes the resources releasable at shutdown.
    group: std.Io.Group = .init,

    /// Create a callback face over `io`.
    ///
    /// - `io`: The I/O implementation in-flight work runs on.
    /// - Returns: The initialised value.
    pub fn init(io: std.Io) Self {
        return .{ .io = io };
    }

    /// Wait for every in-flight operation, then release the group.
    ///
    /// Callbacks for outstanding work still fire, so the caller's contexts must
    /// remain valid until this returns.
    pub fn deinit(self: *Self) void {
        self.group.await(self.io) catch {
            // Cancellation during shutdown is the expected way out, not a fault.
            self.group.cancel(self.io);
        };
    }

    /// Cancel every in-flight operation and wait for them to unwind.
    pub fn cancelAll(self: *Self) void {
        self.group.cancel(self.io);
    }

    /// Read up to `range` bytes, delivering them to `completion`.
    ///
    /// - `node`: The asset to read.
    /// - `range`: The byte range to read; defaults to the whole asset.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn read(self: *Self, node: *mod.Node, range: mod.Range, completion: Completion([]u8)) void {
        self.submit(mod.Node.read, .{ node, range }, completion);
    }

    /// Write up to `range` bytes into `writer`, reporting the outcome to `completion`.
    ///
    /// - `node`: The asset to stream.
    /// - `writer`: Where the bytes are written.
    /// - `range`: The byte range to stream; defaults to the whole asset.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn streamTo(self: *Self, node: *mod.Node, writer: *std.Io.Writer, range: mod.Range, completion: Completion(void)) void {
        self.submit(mod.Node.streamTo, .{ node, writer, range }, completion);
    }

    /// Begin replacing an asset's contents, reporting the outcome to `completion`.
    ///
    /// - `node`: The asset to replace.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn open(self: *Self, node: *mod.Node, completion: Completion(void)) void {
        self.submit(mod.Node.open, .{node}, completion);
    }

    /// Overwrite part of an existing asset, reporting the outcome to `completion`.
    ///
    /// - `node`: The asset to overwrite.
    /// - `bytes`: The contents to lay down.
    /// - `offset`: Where the overwrite starts.
    /// - `length`: How much of `bytes` to use.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn write(self: *Self, node: *mod.Node, bytes: []const u8, offset: u64, length: mod.RangeLength, completion: Completion(void)) void {
        self.submit(mod.Node.write, .{ node, bytes, offset, length }, completion);
    }

    /// Append to an existing asset, reporting the outcome to `completion`.
    ///
    /// - `node`: The asset to extend.
    /// - `bytes`: The bytes to append.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn append(self: *Self, node: *mod.Node, bytes: []const u8, completion: Completion(void)) void {
        self.submit(mod.Node.append, .{ node, bytes }, completion);
    }

    /// Shrink an asset, reporting the outcome to `completion`.
    ///
    /// - `node`: The asset to shrink.
    /// - `length`: The size to shrink to.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn truncate(self: *Self, node: *mod.Node, length: u64, completion: Completion(void)) void {
        self.submit(mod.Node.truncate, .{ node, length }, completion);
    }

    /// Commit a staged replacement, or make the asset durable when none is staged,
    /// reporting the outcome to `completion`.
    ///
    /// - `node`: The asset to commit or make durable.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn sync(self: *Self, node: *mod.Node, completion: Completion(void)) void {
        self.submit(mod.Node.sync, .{node}, completion);
    }

    /// Open a walk beneath the address, delivering the iterator to `completion`.
    ///
    /// - `node`: The directory whose contents are walked.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn enumerate(self: *Self, node: *mod.Node, completion: Completion(mod.StorageIterator)) void {
        self.submit(mod.Node.enumerate, .{node}, completion);
    }

    /// Populate the node's attributes, reporting the outcome to `completion`.
    ///
    /// - `node`: The asset whose attributes are filled in.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn fetchAttributes(self: *Self, node: *mod.Node, completion: Completion(void)) void {
        self.submit(mod.Node.fetchAttributes, .{node}, completion);
    }

    /// Delete an asset, reporting the outcome to `completion`.
    ///
    /// - `node`: The asset to delete.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn remove(self: *Self, node: *mod.Node, completion: Completion(void)) void {
        self.submit(mod.Node.remove, .{node}, completion);
    }

    /// Report whether anything exists at the address, through `completion`.
    ///
    /// - `node`: The asset or directory to test for.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn exists(self: *Self, node: *mod.Node, completion: Completion(bool)) void {
        self.submit(mod.Node.exists, .{node}, completion);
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

        self.group.concurrent(self.io, Task.run, .{ args, completion }) catch |err| {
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

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///async.txt");
    defer node.deinit();
    try node.open();
    try node.append("payload");
    try node.sync();

    var async_storage = mod.AsyncStorage.init(std.testing.io);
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

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///missing.txt");
    defer node.deinit();

    var async_storage = mod.AsyncStorage.init(std.testing.io);
    var recorder: Recorder([]u8) = .{};
    async_storage.read(&node, .all, recorder.completion());
    async_storage.deinit();

    // The typed error survives the callback rather than degrading to a code.
    try std.testing.expect(recorder.called);
    try std.testing.expectError(mod.StorageError.NotFound, recorder.result);
}

test "async storage completes a write and an exists check" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///async-write.bin");
    defer node.deinit();

    var async_storage = mod.AsyncStorage.init(std.testing.io);

    var created: Recorder(void) = .{};
    try node.open();
    try node.append("abc");
    async_storage.sync(&node, created.completion());

    var present: Recorder(bool) = .{};
    async_storage.exists(&node, present.completion());

    async_storage.deinit();

    try created.result;
    try std.testing.expect(try present.result);
}

test "async storage runs many operations concurrently" {
    const allocator = std.testing.allocator;

    var async_storage = mod.AsyncStorage.init(std.testing.io);

    const count = 32;
    var nodes: [count]mod.Node = undefined;
    var recorders: [count]Recorder(void) = @splat(.{});
    var urls: [count][32]u8 = undefined;

    for (&nodes, &urls, 0..) |*node, *url, index| {
        const text = try std.fmt.bufPrint(url, "memory:///bulk/{d}.bin", .{index});
        node.* = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, text);
    }
    defer for (&nodes) |*node| node.deinit();

    for (&nodes, &recorders) |*node, *recorder| {
        try node.open();
        try node.append("x");
        async_storage.sync(node, recorder.completion());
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

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///shared-face.bin");
    defer node.deinit();

    var async_storage = mod.AsyncStorage.init(std.testing.io);
    var recorder: Recorder(void) = .{};
    try node.open();
    try node.append("written asynchronously");
    async_storage.sync(&node, recorder.completion());
    async_storage.deinit();
    try recorder.result;

    // One implementation, two faces: the synchronous read sees the async write.
    const bytes = try node.read(.all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("written asynchronously", bytes);
}

test "async storage keeps concurrent reads separate" {
    const allocator = std.testing.allocator;

    const count = 24;
    var nodes: [count]mod.Node = undefined;
    var urls: [count][48]u8 = undefined;
    var bodies: [count][8]u8 = undefined;

    for (&nodes, &urls, &bodies, 0..) |*node, *url, *body, index| {
        const text = try std.fmt.bufPrint(url, "memory:///race/{d}.bin", .{index});
        node.* = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, text);
        // `bufPrint` does not terminate, so the returned slice is the payload —
        // the buffer's remaining bytes are undefined.
        const payload = try std.fmt.bufPrint(body, "{d}", .{index});
        try node.open();
        try node.append(payload);
        try node.sync();
    }
    defer for (&nodes) |*node| node.deinit();

    var async_storage = mod.AsyncStorage.init(std.testing.io);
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
