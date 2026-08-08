const std = @import("std");
const mod = @import("module.zig");

/// How much of an asset an operation touches.
///
/// Replaces the Swift package's `offset: Int64 = 0, length: Int64 = .max` pair.
/// A length is a plain count saturating at `unlimited`, which clamps to whatever
/// remains — so "to the end" needs no separate case and `@min` is the whole of the
/// arithmetic. The C surface spells the same idea as `limit` plus `has_limit`,
/// because there a zeroed struct has to mean "all of it" rather than "none of it".
pub const Range = struct {
    const Self = @This();

    /// Byte offset to start at.
    offset: u64 = 0,

    /// How many bytes to take from `offset`. Defaults to everything remaining.
    length: u64 = Self.unlimited,

    /// Everything remaining from the offset. Larger than any real asset, so it
    /// always clamps to what is actually there.
    pub const unlimited: u64 = std.math.maxInt(u64);

    /// The whole asset.
    pub const all: Self = .{};

    /// How much of a buffer a length cap actually lays down.
    ///
    /// A cap wider than the buffer writes the buffer and stops, so `unlimited`
    /// needs no special case.
    ///
    /// - `length`: The cap, saturating at `unlimited`.
    /// - `buffer_len`: The buffer's length.
    /// - Returns: The number of bytes to lay down.
    pub fn cap(length: u64, buffer_len: usize) usize {
        return @intCast(@min(length, buffer_len));
    }

    /// Clamp this range against an asset of `size` bytes, yielding the start and
    /// count that actually apply. A start past the end yields a count of zero.
    ///
    /// - `size`: The asset's size.
    /// - Returns: The start offset and byte count that actually apply.
    pub fn clamp(self: Self, size: u64) struct { start: u64, count: u64 } {
        const start = @min(self.offset, size);
        const available = size - start;
        return .{ .start = start, .count = @min(self.length, available) };
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "range defaults to the whole asset" {
    const clamped = mod.Range.all.clamp(100);
    try std.testing.expectEqual(0, clamped.start);
    try std.testing.expectEqual(100, clamped.count);
}

test "range clamps a bounded length" {
    const clamped = (mod.Range{ .offset = 10, .length = 5 }).clamp(100);
    try std.testing.expectEqual(10, clamped.start);
    try std.testing.expectEqual(5, clamped.count);
}

test "range clamps a length that runs past the end" {
    const clamped = (mod.Range{ .offset = 90, .length = 50 }).clamp(100);
    try std.testing.expectEqual(90, clamped.start);
    try std.testing.expectEqual(10, clamped.count);
}

test "range past the end yields nothing" {
    const clamped = (mod.Range{ .offset = 500 }).clamp(100);
    try std.testing.expectEqual(100, clamped.start);
    try std.testing.expectEqual(0, clamped.count);
}
