const std = @import("std");
const mod = @import("module.zig");

/// Where a range lands on an asset of a known size.
pub const ClampedRange = struct {
    const Self = @This();

    /// Byte offset to start at, never past the asset's end.
    start: u64,

    /// How many bytes there are to take from `start`.
    count: u64,
};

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

    /// Reports how many bytes of a buffer a length cap lays down.
    ///
    /// Callers use this where a write is bounded by both a caller-supplied cap and
    /// the buffer actually handed over. A cap wider than the buffer lays the whole
    /// buffer down and stops, so `unlimited` needs no separate case, and a cap of
    /// zero lays nothing down rather than failing.
    ///
    /// - `length`: The cap, saturating at `unlimited`.
    /// - `buffer_len`: The buffer's length.
    /// - Returns: The number of bytes to lay down.
    pub fn cap(length: u64, buffer_len: usize) usize {
        return @intCast(@min(length, buffer_len));
    }

    /// Clamps this range against an asset of `size` bytes.
    ///
    /// Every backend calls this before touching an asset, so a range that overruns
    /// what is stored is answered with what is there rather than an error. A start
    /// at or past the end yields a count of zero — an empty result, not a failure —
    /// and `unlimited` always clamps to whatever remains.
    ///
    /// - `size`: The asset's size.
    /// - Returns: The start offset and byte count that actually apply.
    pub fn clamp(self: *const Self, size: u64) ClampedRange {
        const start = @min(self.offset, size);
        const available = size - start;
        return ClampedRange{ .start = start, .count = @min(self.length, available) };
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
