const std = @import("std");
const log = std.log.scoped(.zigstorage_node_pinned_reader);
const mod = @import("module.zig");

/// A node's asset as a pull `std.Io.Reader` that stays open from `init` to
/// `deinit`, on every backend: `NodeReader` for a reader kept for a whole parse.
///
/// Pinned twice over: to the asset as it opened it (a commit renaming a new file
/// over the address does not move it), and to its own address, since `interface`
/// points back into it.
///
/// `NodeReader` makes every fill a ranged `read`; on a file that is the path
/// built, the file opened, read into an allocation, closed, and the bytes copied
/// out. Where the backend has a file to hold (`file://`, `container://`), this
/// reader opens it once (`Node.openFile`) and fills by positional reads straight
/// into the caller's bytes and its buffer, so a parser pulling a large file pays
/// one open, not one per fill — and `seekTo` moves without reopening it.
///
/// Holding the handle also reads one file throughout: a commit renames a new file
/// over the address, and this reader keeps reading the one it opened, where
/// `NodeReader`'s separate reads could splice the old contents onto the new. A
/// file grown in place (`write`, `append`) is that same file, so the bytes it
/// gains are read as they land: reaching its end is no promise it stays there,
/// and a read after more was appended carries on.
///
/// Where the backend has no file to hold (`memory://`, `bundle://`, `http://`, for
/// which `openFile` reports `Unsupported`) it fills by ranged reads, as
/// `NodeReader` does, so a caller writes one path for every backend.
///
/// It must be closed with `deinit`. Zig-only, like `NodeReader`: it adds no
/// operation, only a shape; across C and Swift the same thing is the ranged read.
pub const NodePinnedReader = struct {
    const Self = @This();

    /// The asset being read; borrowed, and must outlive the reader.
    node: *mod.Node,
    /// The file held open, or null where the scheme has none and fills are ranged reads.
    file: ?std.Io.File,
    /// Where the next fill starts: the file position just past the buffer's bytes.
    offset: u64,
    /// Why the last fill failed, since the interface can only say `ReadFailed`.
    err: ?mod.StorageError = null,
    /// The reader to hand out, as `&reader.interface`.
    interface: std.Io.Reader,

    /// Opens `node`'s file and builds a reader over it, starting at `offset`.
    ///
    /// The reader is returned by value and its `interface` refers back to it, so it
    /// must stay at one address while it is read — as `std.Io.File.Reader` must.
    ///
    /// - `node`: The asset to read; borrowed, and must outlive the reader.
    /// - `offset`: The first byte to read.
    /// - `buffer`: The reader's buffer, which bounds each fill; borrowed.
    /// - Returns: The reader, to close with `deinit`; fails as `Node.openFile`
    ///   does (a missing file is `NotFound` here, not at the first read), except
    ///   that a scheme with no file reads by ranges instead.
    pub fn init(node: *mod.Node, offset: u64, buffer: []u8) mod.StorageError!Self {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        const file: ?std.Io.File = node.openFile(.{ .mode = .read }) catch |err| switch (err) {
            mod.StorageError.Unsupported => null,
            else => return err,
        };
        return Self{
            .node = node,
            .file = file,
            .offset = offset,
            .interface = .{
                .vtable = &.{ .stream = Self.stream, .readVec = Self.readVec },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    /// Closes the file; the reader reads nothing more.
    pub fn deinit(self: *Self) void {
        if (self.file) |file| {
            file.close(self.node.io);
        }
        self.file = null;
    }

    /// Where the next byte read comes from: the file position less what is buffered.
    ///
    /// - Returns: The offset.
    pub fn position(self: *const Self) u64 {
        return self.offset - self.interface.bufferedLen();
    }

    /// Moves to `offset`, keeping the buffer when the offset lies inside it.
    ///
    /// Anywhere else the buffer is dropped and the next fill reads from there, on
    /// the same handle: nothing is reopened.
    ///
    /// - `offset`: The next byte to read.
    pub fn seekTo(self: *Self, offset: u64) void {
        const at = self.position();
        if (offset >= at and offset <= self.offset) {
            self.interface.toss(@intCast(offset - at));
            return;
        }
        self.interface.seek = 0;
        self.interface.end = 0;
        self.offset = offset;
    }

    /// Reads at the running offset into `destinations`, in turn.
    ///
    /// - `destinations`: Where the bytes go.
    /// - Returns: How many bytes were read, 0 at the end; `ReadFailed` with `err` set on a failure.
    fn fill(self: *Self, destinations: []const []u8) std.Io.Reader.Error!usize {
        const file = self.file orelse return mod.NodeReader.readRanged(self.node, self.offset, destinations) catch |err| {
            self.err = err;
            return error.ReadFailed;
        };
        return file.readPositional(self.node.io, destinations, self.offset) catch |err| {
            self.err = mod.FileBackend.mapError(err);
            return error.ReadFailed;
        };
    }

    /// Fills `data`, then the buffer's room, from one read at the running offset.
    ///
    /// - `r`: The interface, inside a `NodePinnedReader`.
    /// - `data`: Where the bytes go first; what does not fit them lands in the buffer.
    /// - Returns: How many bytes went to `data`; `EndOfStream` at the end, `ReadFailed` with `err` set on a failure.
    fn readVec(r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const self: *Self = @alignCast(@fieldParentPtr("interface", r));
        // SAFETY: `writableVector` fills the prefix it reports.
        var vectors: [8][]u8 = undefined;
        // `data`, then the whole buffer once it is drained (moved back), else its room.
        const count, const data_size = try r.writableVector(&vectors, data);
        const destinations = vectors[0..count];
        var room: usize = 0;
        for (destinations) |destination| {
            room += destination.len;
        }
        if (room == 0) {
            return 0;
        }
        const read = try self.fill(destinations);
        if (read == 0) {
            return error.EndOfStream;
        }
        self.offset += read;
        // What went past `data` landed in the buffer, after what it held.
        if (read > data_size) {
            r.end += read - data_size;
            return data_size;
        }
        return read;
    }

    /// Fills the writer from one read at the running offset.
    ///
    /// - `r`: The interface, inside a `NodePinnedReader`.
    /// - `w`: Where the bytes go.
    /// - `limit`: The most bytes to deliver.
    /// - Returns: How many bytes were delivered; `EndOfStream` at the end, `ReadFailed` with `err` set on a failure.
    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *Self = @alignCast(@fieldParentPtr("interface", r));
        const dest = limit.slice(try w.writableSliceGreedy(1));
        // Nothing asked for is nothing delivered — not the end of the stream.
        if (dest.len == 0) {
            return 0;
        }
        const read = try self.fill(&.{dest});
        if (read == 0) {
            return error.EndOfStream;
        }
        w.advance(read);
        self.offset += read;
        return read;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "node pinned reader pulls a file whole, from an offset, and after a seek" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    var node = try scratch.node("records.bin");
    defer node.deinit();
    var source: std.Io.Reader = .fixed("0123456789abcdefghijklmnopqrstuvwxyz");
    try node.streamFrom(&source);

    // SAFETY: the reader fills the prefix it reports; nothing else is read.
    var buffer: [8]u8 = undefined;
    var reader = try node.pinnedReader(4, &buffer);
    defer reader.deinit();
    try std.testing.expect(reader.file != null);
    // SAFETY: each read fills it before it is compared.
    var record: [6]u8 = undefined;
    try reader.interface.readSliceAll(&record);
    try std.testing.expectEqualStrings("456789", &record);
    try std.testing.expectEqual(@as(u64, 10), reader.position());

    // Inside the buffer: tossed, not refilled.
    const buffered = reader.interface.bufferedLen();
    reader.seekTo(11);
    try std.testing.expectEqual(buffered - 1, reader.interface.bufferedLen());
    try reader.interface.readSliceAll(record[0..3]);
    try std.testing.expectEqualStrings("bcd", record[0..3]);

    // Back before it, and past its end: read again from there.
    reader.seekTo(1);
    try reader.interface.readSliceAll(record[0..3]);
    try std.testing.expectEqualStrings("123", record[0..3]);
    reader.seekTo(30);
    const rest = try reader.interface.allocRemaining(allocator, .unlimited);
    defer allocator.free(rest);
    try std.testing.expectEqualStrings("uvwxyz", rest);
}

test "node pinned reader reads what a file gains in place after reaching its end" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    var node = try scratch.node("growing.bin");
    defer node.deinit();
    var source: std.Io.Reader = .fixed("first ");
    try node.streamFrom(&source);

    // SAFETY: the reader fills the prefix it reports; nothing else is read.
    var buffer: [16]u8 = undefined;
    var reader = try node.pinnedReader(0, &buffer);
    defer reader.deinit();
    const before = try reader.interface.allocRemaining(allocator, .unlimited);
    defer allocator.free(before);
    try std.testing.expectEqualStrings("first ", before);

    // Grown in place, the same file: the reader carries on where it stopped.
    try node.append("second");
    const after = try reader.interface.allocRemaining(allocator, .unlimited);
    defer allocator.free(after);
    try std.testing.expectEqualStrings("second", after);
}

test "node pinned reader keeps reading the file it opened across a commit" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    var node = try scratch.node("replaced.bin");
    defer node.deinit();
    var old: std.Io.Reader = .fixed("old contents here");
    try node.streamFrom(&old);

    // SAFETY: the reader fills the prefix it reports; nothing else is read.
    var buffer: [4]u8 = undefined;
    var reader = try node.pinnedReader(0, &buffer);
    defer reader.deinit();
    // SAFETY: each read fills it before it is compared.
    var record: [4]u8 = undefined;
    try reader.interface.readSliceAll(&record);
    try std.testing.expectEqualStrings("old ", &record);

    // A session renames a new file over the address; the held file is the old one.
    var new: std.Io.Reader = .fixed("NEW CONTENTS HERE");
    try node.streamFrom(&new);
    // SAFETY: the read fills it before it is compared.
    var rest: [13]u8 = undefined;
    try reader.interface.readSliceAll(&rest);
    try std.testing.expectEqualStrings("contents here", &rest);
}

test "node pinned reader reads by ranges where the scheme has no file" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///node-pinned-reader/asset.bin");
    defer node.deinit();
    defer node.remove() catch {};
    var source: std.Io.Reader = .fixed("0123456789abcdefghij");
    try node.streamFrom(&source);

    // SAFETY: the reader fills the prefix it reports; nothing else is read.
    var buffer: [4]u8 = undefined;
    var reader = try node.pinnedReader(2, &buffer);
    defer reader.deinit();
    try std.testing.expect(reader.file == null);
    // SAFETY: the read fills it before it is compared.
    var record: [3]u8 = undefined;
    try reader.interface.readSliceAll(&record);
    try std.testing.expectEqualStrings("234", &record);
    reader.seekTo(15);
    const rest = try reader.interface.allocRemaining(allocator, .unlimited);
    defer allocator.free(rest);
    try std.testing.expectEqualStrings("fghij", rest);
}

test "node pinned reader fails a missing file at once" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    var missing = try scratch.node("missing.bin");
    defer missing.deinit();
    // SAFETY: never read; the open fails first.
    var buffer: [4]u8 = undefined;
    try std.testing.expectError(mod.StorageError.NotFound, missing.pinnedReader(0, &buffer));
}
