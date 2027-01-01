const std = @import("std");
const log = std.log.scoped(.zigstorage_node_writer);
const mod = @import("module.zig");

/// A node's replacement contents as a push `std.Io.Writer`, committed whole.
///
/// The counterpart to `NodeReader`, and the piece `streamTo` was missing: that one
/// pushes an asset into a writer, `streamFrom` takes one in only from a reader, so
/// one node could not be streamed into another without pulling through repeated
/// ranged reads. This is a session behind the writer interface — `init` opens it,
/// every write is an `append`, `finish` saves — so a copy is
///
///     var into = try dest.writer(&buffer);
///     defer into.deinit();
///     try source.streamTo(&into.interface, .all);
///     try into.finish();
///
/// and it is atomic as every session is: nothing is visible until `finish`, and
/// a writer abandoned before it, by an error anywhere, leaves the asset untouched.
///
/// Zig-only, like `NodeReader`. It adds no operation, only a shape: across C and
/// Swift the same thing is the session already exported.
pub const NodeWriter = struct {
    const Self = @This();

    /// The asset being replaced; borrowed, and must outlive the writer.
    node: *mod.Node,
    /// Whether the session is still open, so `deinit` knows to discard it.
    open: bool,
    /// Why the last write failed, since the interface can only say `WriteFailed`.
    err: ?mod.StorageError = null,
    /// The writer to hand out, as `&writer.interface`.
    interface: std.Io.Writer,

    /// Opens a session on `node` and builds a writer over it.
    ///
    /// The writer is returned by value and its `interface` refers back to it, so it
    /// must stay at one address while it is written — as `std.Io.File.Writer` must.
    ///
    /// - `node`: The asset to replace; borrowed, and must outlive the writer.
    /// - `buffer`: The writer's buffer, which sizes each `append`; borrowed.
    /// - Returns: The writer; fails as `Node.open` does.
    pub fn init(node: *mod.Node, buffer: []u8) mod.StorageError!Self {
        try node.open();
        return Self{
            .node = node,
            .open = true,
            .interface = .{ .vtable = &.{ .drain = Self.drain }, .buffer = buffer },
        };
    }

    /// Discards the session unless `finish` committed it.
    pub fn deinit(self: *Self) void {
        if (self.open) {
            self.node.close();
        }
        self.open = false;
    }

    /// Writes out what is buffered and commits the session.
    ///
    /// On failure the session is discarded and the asset keeps its previous
    /// contents, so there is nothing to retry against: a caller starts again. A
    /// write that failed earlier fails this too, even if the caller carried on past
    /// its `WriteFailed`: what was staged has a hole in it, and committing it would
    /// publish a truncated body.
    ///
    /// - Returns: Nothing; the storage error behind a failed write or save.
    pub fn finish(self: *Self) mod.StorageError!void {
        errdefer self.deinit();
        if (self.err) |failure| {
            return failure;
        }
        self.interface.flush() catch return self.err orelse mod.StorageError.Permanent;
        try self.node.save();
        self.open = false;
    }

    /// Appends whatever was buffered and everything being written.
    ///
    /// - `w`: The interface, inside a `NodeWriter`.
    /// - `data`: The slices being written, the last repeated `splat` times.
    /// - `splat`: How many times the last slice is written.
    /// - Returns: The bytes taken from `data`, which is all of them; `WriteFailed` with `err` set on a storage failure.
    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Self = @alignCast(@fieldParentPtr("interface", w));
        try self.put(w.buffered());
        w.end = 0;
        var taken: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.put(bytes);
            taken += bytes.len;
        }
        const pattern = data[data.len - 1];
        try self.putRepeated(pattern, splat);
        return taken + pattern.len * splat;
    }

    /// Appends one slice `count` times, batched so a long splat is a few appends.
    ///
    /// A splat arrives as one slice and a count — `splatByteAll(0, 1 << 20)` is a
    /// single byte and a million — and each `append` may take a lock or a system
    /// call, so the pattern is laid end to end in the writer's buffer, which
    /// `drain` has already emptied and `data` may never alias.
    ///
    /// - `pattern`: The slice to repeat.
    /// - `count`: How many times to append it.
    /// - Returns: Nothing; `WriteFailed` with `err` set when an append fails.
    fn putRepeated(self: *Self, pattern: []const u8, count: usize) std.Io.Writer.Error!void {
        if (pattern.len == 0 or count == 0) {
            return;
        }
        const buffer = self.interface.buffer;
        const per_batch = @min(count, buffer.len / pattern.len);
        if (per_batch < 2) {
            for (0..count) |_| {
                try self.put(pattern);
            }
            return;
        }
        for (0..per_batch) |i| {
            @memcpy(buffer[i * pattern.len ..][0..pattern.len], pattern);
        }
        var remaining = count;
        while (remaining > 0) {
            const batch = @min(remaining, per_batch);
            try self.put(buffer[0 .. batch * pattern.len]);
            remaining -= batch;
        }
    }

    /// Appends one slice to the session.
    ///
    /// - `bytes`: The slice; an empty one is skipped.
    /// - Returns: Nothing; `WriteFailed` with `err` set when the append fails.
    fn put(self: *Self, bytes: []const u8) std.Io.Writer.Error!void {
        // Once one append has failed the staged body is short, so nothing after it
        // may land: the writer stays failed until `finish` or `deinit` ends it.
        if (self.err != null) {
            return error.WriteFailed;
        }
        if (bytes.len == 0) {
            return;
        }
        self.node.append(bytes) catch |err| {
            log.debug("{s}:{d} :: append failed [{s}] [{t}]", .{ @src().file, @src().line, self.node.urlString(), err });
            self.err = err;
            return error.WriteFailed;
        };
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "node writer commits only at finish" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///node-writer/commit.bin");
    defer node.deinit();
    defer node.remove() catch {};

    // SAFETY: the writer fills the prefix it reports; nothing else is read.
    var buffer: [4]u8 = undefined;
    var into = try node.writer(&buffer);
    defer into.deinit();
    // Longer than the buffer, so it drains partway as well as at the end.
    try into.interface.writeAll("written through ");
    try into.interface.splatByteAll('!', 3);
    try std.testing.expect(node.isOpen());
    try std.testing.expectError(mod.StorageError.NotFound, node.read(.all));

    try into.finish();
    try std.testing.expect(!node.isOpen());
    const stored = try node.read(.all);
    defer allocator.free(stored);
    try std.testing.expectEqualStrings("written through !!!", stored);
}

test "node writer batches a long splat into whole buffers" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///node-writer/splat.bin");
    defer node.deinit();
    defer node.remove() catch {};

    // SAFETY: the writer fills the prefix it reports; nothing else is read.
    var buffer: [64]u8 = undefined;
    var into = try node.writer(&buffer);
    defer into.deinit();
    // A pattern that does not divide the buffer, repeated past several batches.
    try into.interface.splatBytesAll("abc", 1000);
    try into.interface.splatByteAll('!', 5000);
    try into.finish();

    const stored = try node.read(.all);
    defer allocator.free(stored);
    try std.testing.expectEqual(@as(usize, 3 * 1000 + 5000), stored.len);
    for (0..1000) |i| {
        try std.testing.expectEqualStrings("abc", stored[i * 3 ..][0..3]);
    }
    try std.testing.expect(std.mem.allEqual(u8, stored[3000..], '!'));
}

test "node writer abandoned before finish leaves the asset as it was" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///node-writer/abandon.bin");
    defer node.deinit();
    defer node.remove() catch {};
    var source: std.Io.Reader = .fixed("before");
    try node.streamFrom(&source);

    {
        // SAFETY: the writer fills the prefix it reports; nothing else is read.
        var buffer: [4]u8 = undefined;
        var into = try node.writer(&buffer);
        defer into.deinit();
        try into.interface.writeAll("never committed");
    }

    try std.testing.expect(!node.isOpen());
    const stored = try node.read(.all);
    defer allocator.free(stored);
    try std.testing.expectEqualStrings("before", stored);
}

test "node writer refuses a scheme that cannot be written" {
    if (!mod.Platform.is_darwin) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "bundle:///Info.plist");
    defer node.deinit();

    // SAFETY: never written; `init` fails first.
    var buffer: [4]u8 = undefined;
    try std.testing.expectError(mod.StorageError.Unsupported, node.writer(&buffer));
}

test "node writer never commits after a write has failed" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///node-writer/failed.bin");
    defer node.deinit();

    // SAFETY: the writer fills the prefix it reports; nothing else is read.
    var buffer: [8]u8 = undefined;
    var into = try node.writer(&buffer);
    defer into.deinit();
    try into.interface.writeAll("head");

    // The session goes away underneath, so the next drain's append fails.
    node.close();
    try std.testing.expectError(error.WriteFailed, into.interface.writeAll("a body longer than the buffer"));

    // A caller carrying on regardless gets the failure back rather than a commit —
    // even with a fresh session for the leftovers to land in.
    try node.open();
    try std.testing.expectError(mod.StorageError.NotFound, into.finish());
    try std.testing.expectError(mod.StorageError.NotFound, node.read(.all));
}
