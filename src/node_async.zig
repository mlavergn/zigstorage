const std = @import("std");
const log = std.log.scoped(.zigstorage_node_async);
const mod = @import("module.zig");

/// Builds the completion type an operation returning `T` reports through.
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

        /// Delivers `result` to the caller's callback.
        ///
        /// The single place a completion is invoked, so the contract that it runs
        /// exactly once has one enforcement point rather than one per operation.
        ///
        /// - `result`: The outcome to hand back.
        fn invoke(self: *const Self, result: mod.StorageError!T) void {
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
pub const NodeAsync = struct {
    const Self = @This();

    /// The `Io` in-flight work runs on. Where each operation lands is the node's
    /// business, not this field's.
    io: std.Io,
    /// Owns the in-flight tasks. A group rather than per-call futures, because a
    /// completion-callback API has nobody to hold a `Future` — the group is what
    /// makes the resources releasable at shutdown.
    group: std.Io.Group = .init,

    /// Creates a callback face over `io`.
    ///
    /// Takes the `Io` once rather than per call so every operation this adapter
    /// submits runs on the same executor, which is what lets `deinit` wait for all
    /// of them together.
    ///
    /// - `io`: The I/O implementation in-flight work runs on.
    /// - Returns: The initialised value.
    pub fn init(io: std.Io) Self {
        return Self{ .io = io };
    }

    /// Waits for every in-flight operation, then releases the group.
    ///
    /// Callbacks for outstanding work still fire, so the caller's contexts must
    /// remain valid until this returns.
    pub fn deinit(self: *Self) void {
        self.group.await(self.io) catch {
            // Cancellation during shutdown is the expected way out, not a fault.
            self.group.cancel(self.io);
        };
    }

    /// Reads up to `range` bytes, delivering them to `completion`.
    ///
    /// The one operation whose completion carries a payload the caller must
    /// release, which is why its `Completion` is specialised on `[]u8`.
    ///
    /// - `node`: The asset to read.
    /// - `range`: The byte range to read; defaults to the whole asset.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn read(self: *Self, node: *mod.Node, range: mod.Range, completion: Completion([]u8)) void {
        self.submit(mod.Node.read, .{ node, range }, completion);
    }

    /// Writes up to `range` bytes into `writer`, reporting the outcome to `completion`.
    ///
    /// Exists so a consumer can take an asset larger than memory: the bytes reach
    /// `writer` as they are read, and no completion ever carries the whole body.
    ///
    /// - `node`: The asset to stream.
    /// - `writer`: Where the bytes are written.
    /// - `range`: The byte range to stream; defaults to the whole asset.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn streamTo(self: *Self, node: *mod.Node, writer: *std.Io.Writer, range: mod.Range, completion: Completion(void)) void {
        self.submit(mod.Node.streamTo, .{ node, writer, range }, completion);
    }

    /// Replaces an asset's contents from `reader`, reporting the outcome to
    /// `completion`.
    ///
    /// The write-side counterpart to `streamTo`: the source is drained a page at a
    /// time into a session, so neither the caller nor the library ever holds the body
    /// whole, and an asset larger than memory can be stored. Because it commits
    /// through a session, a reader sees the previous contents or the new ones and
    /// never a partial asset — and a failure part-way leaves the asset untouched.
    ///
    /// - `node`: The asset to replace.
    /// - `reader`: The source to drain; must stay valid until the completion runs.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn streamFrom(self: *Self, node: *mod.Node, reader: *std.Io.Reader, completion: Completion(void)) void {
        self.submit(mod.Node.streamFrom, .{ node, reader }, completion);
    }

    /// Begins replacing an asset's contents, reporting the outcome to `completion`.
    ///
    /// The first of the three calls a replacement takes. They only mean what they
    /// say in order, and submissions are concurrent, so a caller chains each from
    /// the previous one's completion.
    ///
    /// - `node`: The asset to replace.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn open(self: *Self, node: *mod.Node, completion: Completion(void)) void {
        self.submit(mod.Node.open, .{node}, completion);
    }

    /// Overwrites part of an existing asset, reporting the outcome to `completion`.
    ///
    /// The in-place counterpart to a session: it edits what is already stored
    /// rather than staging a replacement, so nothing has to be read back first.
    ///
    /// - `node`: The asset to overwrite.
    /// - `bytes`: The contents to lay down.
    /// - `offset`: Where the overwrite starts.
    /// - `length`: How much of `bytes` to use.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn write(self: *Self, node: *mod.Node, bytes: []const u8, offset: u64, length: u64, completion: Completion(void)) void {
        self.submit(mod.Node.write, .{ node, bytes, offset, length }, completion);
    }

    /// Appends to an existing asset, reporting the outcome to `completion`.
    ///
    /// Extends without reading, so a log-shaped writer never pays for the bytes
    /// already stored. Inside a session it is also how a body is built.
    ///
    /// - `node`: The asset to extend.
    /// - `bytes`: The bytes to append.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn append(self: *Self, node: *mod.Node, bytes: []const u8, completion: Completion(void)) void {
        self.submit(mod.Node.append, .{ node, bytes }, completion);
    }

    /// Shrinks an asset, reporting the outcome to `completion`.
    ///
    /// The one way to make an asset smaller without rewriting it, which neither a
    /// session nor `write` can express.
    ///
    /// - `node`: The asset to shrink.
    /// - `length`: The size to shrink to.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn truncate(self: *Self, node: *mod.Node, length: u64, completion: Completion(void)) void {
        self.submit(mod.Node.truncate, .{ node, length }, completion);
    }

    /// Commits a staged replacement, or makes the asset durable when none is staged,
    /// reporting the outcome to `completion`.
    ///
    /// The commit is one step: a reader sees the previous contents or the new ones.
    /// With no session open it is a plain durability barrier instead, so a caller can
    /// batch several in-place mutations behind one device round trip. `memory://` and
    /// `bundle://` have nothing to flush and complete successfully without acting.
    /// A failure to flush is reported as `NotDurable`, which says the write may have
    /// landed and must not simply be retried.
    ///
    /// - `node`: The asset to commit or make durable.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn save(self: *Self, node: *mod.Node, completion: Completion(void)) void {
        self.submit(mod.Node.save, .{node}, completion);
    }

    /// Opens a walk beneath the address, delivering the iterator to `completion`.
    ///
    /// Hands back an iterator rather than an array because a disk walk recurses:
    /// one page of results can be arbitrarily large.
    ///
    /// - `node`: The directory whose contents are walked.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn enumerate(self: *Self, node: *mod.Node, completion: Completion(mod.NodeIterator)) void {
        self.submit(mod.Node.enumerate, .{node}, completion);
    }

    /// Populates the node's attributes, reporting the outcome to `completion`.
    ///
    /// Exists so size, type, and timestamps can be had without reading the bytes,
    /// which for a large asset is the whole point.
    ///
    /// - `node`: The asset whose attributes are filled in.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn fetchAttributes(self: *Self, node: *mod.Node, completion: Completion(void)) void {
        self.submit(mod.Node.fetchAttributes, .{node}, completion);
    }

    /// Deletes an asset, reporting the outcome to `completion`.
    ///
    /// Fails rather than succeeding silently when nothing is there, so a caller
    /// deleting something it believes exists learns that it did not.
    ///
    /// - `node`: The asset to delete.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn remove(self: *Self, node: *mod.Node, completion: Completion(void)) void {
        self.submit(mod.Node.remove, .{node}, completion);
    }

    /// Reports whether anything exists at the address, through `completion`.
    ///
    /// Answers presence without moving bytes. A zero-length asset exists, so a
    /// caller asking whether there is anything to read wants `isEmpty` instead.
    ///
    /// - `node`: The asset or directory to test for.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn exists(self: *Self, node: *mod.Node, completion: Completion(bool)) void {
        self.submit(mod.Node.exists, .{node}, completion);
    }

    /// Creates a directory and its missing parents, reporting the outcome to
    /// `completion`.
    ///
    /// Succeeds when the directory is already there, so a caller preparing a tree
    /// never has to ask first.
    ///
    /// - `node`: The directory to create.
    /// - `mode`: The POSIX mode for the leaf, or null for the platform default.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn createDirectory(self: *Self, node: *mod.Node, mode: ?u32, completion: Completion(void)) void {
        self.submit(mod.Node.createDirectory, .{ node, mode }, completion);
    }

    /// Sets the POSIX mode of an asset or directory, reporting the outcome to
    /// `completion`.
    ///
    /// Fails with `NotFound` when nothing is there, and succeeds without acting where
    /// the medium keeps no mode.
    ///
    /// - `node`: The asset or directory whose mode is set.
    /// - `mode`: The POSIX mode to apply.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn setPermissions(self: *Self, node: *mod.Node, mode: u32, completion: Completion(void)) void {
        self.submit(mod.Node.setPermissions, .{ node, mode }, completion);
    }

    /// Removes a directory and everything beneath it, reporting the outcome to
    /// `completion`.
    ///
    /// The recursive counterpart to `remove`: links inside the tree are unlinked,
    /// never followed, and an asset address fails rather than being deleted.
    ///
    /// - `node`: The directory to remove.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn removeTree(self: *Self, node: *mod.Node, completion: Completion(void)) void {
        self.submit(mod.Node.removeTree, .{node}, completion);
    }

    /// Lists a directory's immediate children, delivering the listing to `completion`.
    ///
    /// One level, directories included, collected when it opens — so the listing the
    /// completion receives does no further I/O and must still be closed.
    ///
    /// - `node`: The directory whose children are listed.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn list(self: *Self, node: *mod.Node, completion: Completion(mod.NodeIterator)) void {
        self.submit(mod.Node.list, .{node}, completion);
    }

    /// Dispatches `operation` and completes through `completion`.
    ///
    /// The callback is invoked from inside the spawned task, not by awaiting from
    /// here — awaiting would make the submission synchronous and defeat the point.
    ///
    /// Public because a caller may need to dispatch a `Node` method this type
    /// exposes no wrapper for — which is how the C-FFI drives every operation from
    /// one code path rather than twelve.
    ///
    /// - `operation`: The `Node` method to run.
    /// - `args`: Arguments to call it with, receiver included.
    /// - `completion`: Invoked exactly once when the operation finishes.
    pub fn submit(self: *Self, comptime operation: anytype, args: std.meta.ArgsTuple(@TypeOf(operation)), completion: anytype) void {
        // The body one submitted operation runs on the executor. Captures the
        // operation and its completion together so the two cannot be paired
        // wrongly, which is the one mistake this indirection prevents. A plain
        // comment, not a doc comment: Zig has no doc comments on locals.
        const Task = struct {
            const Self = @This();

            /// Runs the operation and reports its outcome.
            ///
            /// The body every submitted task shares: it exists so the operation and
            /// its completion are captured together and cannot be paired wrongly.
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
/// Generic over the result type because the async surface reports every operation
/// through the same callback shape but with a different payload — one recorder per
/// result type would be the same code spelled several times, and they would drift.
///
/// - `T`: The result type being recorded.
/// - Returns: A recorder for that result type.
fn Recorder(comptime T: type) type {
    return struct {
        const Self = @This();

        /// The outcome, once one has arrived. Null until then, which is also what
        /// says the completion has not run — no separate flag can fall out of step
        /// with it.
        result: ?(mod.StorageError!T) = null,

        /// Builds a completion that records into this recorder.
        ///
        /// The async surface reports through a callback, so a test has to park the
        /// outcome somewhere it can be examined once the operation has finished —
        /// this is the binding between the two.
        ///
        /// - Returns: A completion bound to this recorder.
        fn completion(self: *Self) Completion(T) {
            return Completion(T){ .context = self, .function = Self.receive };
        }

        /// Records one completion for the test to assert on.
        ///
        /// Stores the whole error union rather than unwrapping it, so a case can
        /// assert on the failure as easily as on the value.
        ///
        /// - `context`: The recorder, passed back untouched.
        /// - `result`: The outcome to record.
        fn receive(context: ?*anyopaque, result: mod.StorageError!T) void {
            const self: *Self = @ptrCast(@alignCast(context.?));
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
    try node.save();

    var node_async = mod.NodeAsync.init(std.testing.io);
    var recorder: Recorder([]u8) = .{};
    node_async.read(&node, .all, recorder.completion());
    node_async.deinit();

    try std.testing.expect(recorder.result != null);
    const bytes = try recorder.result.?;
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("payload", bytes);
}

test "async storage reports failures through the callback" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///missing.txt");
    defer node.deinit();

    var node_async = mod.NodeAsync.init(std.testing.io);
    var recorder: Recorder([]u8) = .{};
    node_async.read(&node, .all, recorder.completion());
    node_async.deinit();

    // The typed error survives the callback rather than degrading to a code.
    try std.testing.expect(recorder.result != null);
    try std.testing.expectError(mod.StorageError.NotFound, recorder.result.?);
}

test "async storage completes a write and an exists check" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///async-write.bin");
    defer node.deinit();

    var node_async = mod.NodeAsync.init(std.testing.io);

    var created: Recorder(void) = .{};
    try node.open();
    try node.append("abc");
    node_async.save(&node, created.completion());
    // Submissions are unordered, so the commit is drained before the question is
    // asked; submitting both at once raced `exists` against the rename.
    node_async.deinit();

    node_async = mod.NodeAsync.init(std.testing.io);
    var present: Recorder(bool) = .{};
    node_async.exists(&node, present.completion());

    node_async.deinit();

    try created.result.?;
    try std.testing.expect(try present.result.?);
}

test "async storage runs many operations concurrently" {
    const allocator = std.testing.allocator;

    var node_async = mod.NodeAsync.init(std.testing.io);

    const count = 32;
    var nodes: [count]mod.Node = undefined;
    var recorders: [count]Recorder(void) = @splat(.{});
    var urls: [count][32]u8 = undefined;

    for (&nodes, &urls, 0..) |*node, *url, index| {
        const text = try std.fmt.bufPrint(url, "memory:///bulk/{d}.bin", .{index});
        node.* = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, text);
    }
    defer for (&nodes) |*node| {
        node.deinit();
    };

    for (&nodes, &recorders) |*node, *recorder| {
        try node.open();
        try node.append("x");
        node_async.save(node, recorder.completion());
    }
    // Draining the group is what guarantees every callback has fired.
    node_async.deinit();

    for (&recorders) |*recorder| {
        try std.testing.expect(recorder.result != null);
        try recorder.result.?;
    }
}

test "async storage shares state with the synchronous face" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///shared-face.bin");
    defer node.deinit();

    var node_async = mod.NodeAsync.init(std.testing.io);
    var recorder: Recorder(void) = .{};
    try node.open();
    try node.append("written asynchronously");
    node_async.save(&node, recorder.completion());
    node_async.deinit();
    try recorder.result.?;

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
        try node.save();
    }
    defer for (&nodes) |*node| {
        node.deinit();
    };

    var node_async = mod.NodeAsync.init(std.testing.io);
    var recorders: [count]Recorder([]u8) = @splat(.{});
    for (&nodes, &recorders) |*node, *recorder| {
        node_async.read(node, .all, recorder.completion());
    }
    node_async.deinit();

    // Each read must return its own asset's bytes, not a neighbour's.
    for (&recorders, 0..) |*recorder, index| {
        const bytes = try recorder.result.?;
        defer allocator.free(bytes);
        var expected: [8]u8 = undefined;
        const text = try std.fmt.bufPrint(&expected, "{d}", .{index});
        try std.testing.expectEqualStrings(text, bytes);
    }
}

test "async storage creates, lists, and sets permissions" {
    const allocator = std.testing.allocator;

    var asset = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///async-dir/child.bin");
    defer asset.deinit();
    try asset.open();
    try asset.save();

    var directory = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///async-dir/");
    defer directory.deinit();

    var node_async = mod.NodeAsync.init(std.testing.io);
    var created: Recorder(void) = .{};
    node_async.createDirectory(&directory, 0o700, created.completion());
    var permitted: Recorder(void) = .{};
    node_async.setPermissions(&directory, 0o700, permitted.completion());
    var listed: Recorder(mod.NodeIterator) = .{};
    node_async.list(&directory, listed.completion());
    node_async.deinit();

    try created.result.?;
    try permitted.result.?;
    var listing = try listed.result.?;
    defer listing.close();
    try std.testing.expectEqualStrings("memory://localhost/async-dir/child.bin", (try listing.next()).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try listing.next());
}

test "async storage removes a tree" {
    const allocator = std.testing.allocator;

    var asset = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///async-tree/deep/child.bin");
    defer asset.deinit();
    try asset.open();
    try asset.save();

    var directory = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///async-tree/");
    defer directory.deinit();

    var node_async = mod.NodeAsync.init(std.testing.io);
    var removed: Recorder(void) = .{};
    node_async.removeTree(&directory, removed.completion());
    node_async.deinit();

    try removed.result.?;
    try std.testing.expect(!try asset.exists());
}
