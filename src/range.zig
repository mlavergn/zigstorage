const std = @import("std");
const mod = @import("module.zig");

/// How much of an asset an operation touches.
///
/// Replaces the Swift package's `offset: Int64 = 0, length: Int64 = .max` pair.
/// `.unlimited` is a tagged case rather than a magic maximum, so "to the end" is
/// stated rather than encoded.
pub const RangeLength = union(enum) {
    /// Everything remaining from the offset.
    unlimited,
    /// An explicit byte count.
    bytes: u64,
};

pub const Range = struct {
    const Self = @This();

    /// Byte offset to start at.
    offset: u64 = 0,

    /// How many bytes to take from `offset`.
    length: RangeLength = .unlimited,

    /// The whole asset.
    pub const all: Self = .{};

    /// Clamp this range against an asset of `size` bytes, yielding the start and
    /// count that actually apply. A start past the end yields a count of zero.
    ///
    /// - `size`: The asset's size.
    /// - Returns: The start offset and byte count that actually apply.
    pub fn clamp(self: Self, size: u64) struct { start: u64, count: u64 } {
        const start = @min(self.offset, size);
        const available = size - start;
        const count = switch (self.length) {
            .unlimited => available,
            .bytes => |wanted| @min(wanted, available),
        };
        return .{ .start = start, .count = count };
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
    const clamped = (mod.Range{ .offset = 10, .length = .{ .bytes = 5 } }).clamp(100);
    try std.testing.expectEqual(10, clamped.start);
    try std.testing.expectEqual(5, clamped.count);
}

test "range clamps a length that runs past the end" {
    const clamped = (mod.Range{ .offset = 90, .length = .{ .bytes = 50 } }).clamp(100);
    try std.testing.expectEqual(90, clamped.start);
    try std.testing.expectEqual(10, clamped.count);
}

test "range past the end yields nothing" {
    const clamped = (mod.Range{ .offset = 500 }).clamp(100);
    try std.testing.expectEqual(100, clamped.start);
    try std.testing.expectEqual(0, clamped.count);
}
