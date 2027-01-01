const std = @import("std");
const log = std.log.scoped(.zigstorage_node_reader);
const mod = @import("module.zig");

/// A node's asset as a pull `std.Io.Reader`, from an offset to its end.
///
/// `streamTo` pushes an asset into a writer; a decompressor, a parser, anything
/// written against `std.Io.Reader` pulls instead. This is the adapter between the
/// two: each fill is one ranged `read`, starting where the last one stopped, so
/// the asset is never held whole and reading can start in the middle of it — one
/// entry of an archive, say. A fill reads what the caller asked for and the
/// buffer's room together, as `std.Io.File.Reader` does: std's default `readVec`
/// never moves a full buffer back, so after the first fill every small read
/// (a parser's header, a field) would otherwise be a ranged read of its own.
///
/// Zig-only. It adds no operation, only a shape: across C and Swift the same
/// thing is the ranged read already exported.
///
/// Successive fills are separate reads, so a commit landing between two of them
/// can splice the previous contents onto the new ones. A reader wanting one
/// consistent snapshot uses `streamTo`, which holds one handle throughout.
pub const NodeReader = struct {
    const Self = @This();

    /// The asset being read; borrowed, and must outlive the reader.
    node: *mod.Node,
    /// Where the next ranged read starts.
    offset: u64,
    /// Why the last fill failed, since the interface can only say `ReadFailed`.
    err: ?mod.StorageError = null,
    /// The reader to hand out, as `&reader.interface`.
    interface: std.Io.Reader,

    /// Builds a reader over `node`'s asset, starting at `offset`.
    ///
    /// The reader is returned by value and its `interface` refers back to it, so it
    /// must stay at one address while it is read — as `std.Io.File.Reader` must.
    ///
    /// - `node`: The asset to read; borrowed, and must outlive the reader.
    /// - `offset`: The first byte to read.
    /// - `buffer`: The reader's buffer, which bounds each ranged read; borrowed.
    /// - Returns: The reader.
    pub fn init(node: *mod.Node, offset: u64, buffer: []u8) Self {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });

        return Self{
            .node = node,
            .offset = offset,
            .interface = .{
                .vtable = &.{ .stream = Self.stream, .readVec = Self.readVec },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    /// One ranged read of `node` at `offset`, laid across `destinations` in turn:
    /// the fill this reader makes, and `NodePinnedReader`'s where there is no file
    /// to hold open.
    ///
    /// - `node`: The asset to read.
    /// - `offset`: The first byte to read.
    /// - `destinations`: Where the bytes go, filled in order.
    /// - Returns: How many bytes were read, 0 past the end; fails as `Node.read`
    ///   does, and `Permanent` when a backend hands back more than was asked.
    pub fn readRanged(node: *mod.Node, offset: u64, destinations: []const []u8) mod.StorageError!usize {
        var room: usize = 0;
        for (destinations) |destination| {
            room += destination.len;
        }
        if (room == 0) {
            return 0;
        }
        const bytes = try node.read(.{ .offset = offset, .length = room });
        defer node.allocator.free(bytes);
        // Every backend honours the length asked for; one that did not would
        // otherwise write past the caller's buffers, so it is a failure instead.
        if (bytes.len > room) {
            return mod.StorageError.Permanent;
        }
        var copied: usize = 0;
        for (destinations) |destination| {
            if (copied == bytes.len) {
                break;
            }
            const part = @min(destination.len, bytes.len - copied);
            @memcpy(destination[0..part], bytes[copied..][0..part]);
            copied += part;
        }
        return bytes.len;
    }

    /// Fills `data`, then the buffer's room, from one ranged read at the running offset.
    ///
    /// - `r`: The interface, inside a `NodeReader`.
    /// - `data`: Where the bytes go first; what does not fit them lands in the buffer.
    /// - Returns: How many bytes went to `data`; `EndOfStream` past the end, `ReadFailed` with `err` set on a storage failure.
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
        const read = Self.readRanged(self.node, self.offset, destinations) catch |err| {
            self.err = err;
            return error.ReadFailed;
        };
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

    /// Fills the writer from one ranged read at the running offset.
    ///
    /// - `r`: The interface, inside a `NodeReader`.
    /// - `w`: Where the bytes go.
    /// - `limit`: The most bytes to deliver.
    /// - Returns: How many bytes were delivered; `EndOfStream` past the end, `ReadFailed` with `err` set on a storage failure.
    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *Self = @alignCast(@fieldParentPtr("interface", r));
        const dest = limit.slice(try w.writableSliceGreedy(1));
        // Nothing asked for is nothing delivered — not the end of the stream, which
        // an empty read would otherwise be taken for mid-asset.
        if (dest.len == 0) {
            return 0;
        }
        const read = Self.readRanged(self.node, self.offset, &.{dest}) catch |err| {
            self.err = err;
            return error.ReadFailed;
        };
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

/// Reads everything a node's reader yields from `offset`.
///
/// - `node`: The asset to read.
/// - `offset`: Where to start.
/// - Returns: The bytes, owned by the testing allocator.
fn readAll(node: *mod.Node, offset: u64) ![]u8 {
    // SAFETY: the reader fills the prefix it reports; nothing else is read.
    var buffer: [4]u8 = undefined;
    var reader = node.reader(offset, &buffer);
    return reader.interface.allocRemaining(std.testing.allocator, .unlimited);
}

test "node reader pulls a memory asset whole and from an offset" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///node-reader/asset.bin");
    defer node.deinit();
    defer node.remove() catch {};
    var source: std.Io.Reader = .fixed("0123456789");
    try node.streamFrom(&source);

    const whole = try readAll(&node, 0);
    defer allocator.free(whole);
    try std.testing.expectEqualStrings("0123456789", whole);

    const rest = try readAll(&node, 7);
    defer allocator.free(rest);
    try std.testing.expectEqualStrings("789", rest);
}

test "node reader yields nothing from an empty asset and keeps the error behind a missing one" {
    const allocator = std.testing.allocator;
    var empty = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///node-reader/empty.bin");
    defer empty.deinit();
    defer empty.remove() catch {};
    try empty.open();
    try empty.save();
    const none = try readAll(&empty, 0);
    defer allocator.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);

    var missing = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///node-reader/missing.bin");
    defer missing.deinit();
    // SAFETY: the reader fills the prefix it reports; nothing else is read.
    var buffer: [8]u8 = undefined;
    var reader = missing.reader(0, &buffer);
    try std.testing.expectError(error.ReadFailed, reader.interface.allocRemaining(allocator, .unlimited));
    try std.testing.expectEqual(mod.StorageError.NotFound, reader.err.?);
}

test "node reader pulls a file asset through a decompressor" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;

    var scratch = try mod.Scratch.init();
    defer scratch.deinit();

    // A text compressed with the standard library, stored through the node.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    for (0..64) |_| {
        try text.appendSlice(allocator, "the same line, over and over; ");
    }
    // SAFETY: the compressor writes it before anything reads it.
    var packed_storage: [4096]u8 = undefined;
    var packed_bytes: std.Io.Writer = .fixed(&packed_storage);
    // SAFETY: the compressor's window; it writes before it reads.
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var compressor = try std.compress.flate.Compress.init(&packed_bytes, &window, .gzip, .default);
    try compressor.writer.writeAll(text.items);
    try compressor.finish();

    var node = try scratch.node("packed.gz");
    defer node.deinit();
    var source: std.Io.Reader = .fixed(packed_bytes.buffered());
    try node.streamFrom(&source);

    // SAFETY: the reader fills the prefix it reports; nothing else is read.
    var buffer: [64]u8 = undefined;
    var reader = node.reader(0, &buffer);
    // SAFETY: the decompressor's window; it writes before it reads.
    var history: [std.compress.flate.max_window_len]u8 = undefined;
    var inflate: std.compress.flate.Decompress = .init(&reader.interface, .gzip, &history);
    const unpacked = try inflate.reader.allocRemaining(allocator, .unlimited);
    defer allocator.free(unpacked);
    try std.testing.expectEqualStrings(text.items, unpacked);
}

test "node reader refills its buffer for small reads once it has been filled" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///node-reader/records.bin");
    defer node.deinit();
    defer node.remove() catch {};
    var source: std.Io.Reader = .fixed("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ");
    try node.streamFrom(&source);

    // SAFETY: the reader fills the prefix it reports; nothing else is read.
    var buffer: [16]u8 = undefined;
    var reader = node.reader(0, &buffer);
    // SAFETY: each read fills it before it is compared.
    var record: [16]u8 = undefined;
    // A read the buffer's size fills the caller and the buffer at once.
    try reader.interface.readSliceAll(&record);
    try std.testing.expectEqualStrings("0123456789abcdef", &record);
    try std.testing.expectEqual(@as(usize, 16), reader.interface.bufferedLen());
    // Three, then the thirteen left: the buffer drained exactly.
    for ([_][]const u8{ "ghi", "jklmnopqrstuv" }) |expected| {
        try reader.interface.readSliceAll(record[0..expected.len]);
        try std.testing.expectEqualStrings(expected, record[0..expected.len]);
    }
    try std.testing.expectEqual(@as(usize, 0), reader.interface.bufferedLen());
    // The next small read refills the whole buffer with it, rather than
    // reading only its own three bytes: std's default `readVec` never moves a
    // full buffer back, which left 0 buffered here.
    try reader.interface.readSliceAll(record[0..3]);
    try std.testing.expectEqualStrings("wxy", record[0..3]);
    try std.testing.expectEqual(@as(usize, 16), reader.interface.bufferedLen());
    const rest = try reader.interface.allocRemaining(allocator, .unlimited);
    defer allocator.free(rest);
    try std.testing.expectEqualStrings("zABCDEFGHIJKLMNOPQRSTUVWXYZ", rest);
}
