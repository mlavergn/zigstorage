const std = @import("std");
const mod = @import("module.zig");

/// Options for `write`, which overwrites part of an asset that must already exist.
pub const WriteOptions = struct {
    const Self = @This();

    /// The bytes to lay down.
    bytes: []const u8,

    /// Where to start. Must be within the asset — writing past the end fails
    /// rather than leaving a hole.
    offset: u64 = 0,

    /// How much of `bytes` to use.
    length: mod.RangeLength = .unlimited,

    /// How many bytes of `bytes` this actually writes.
    /// - Returns: How many bytes of `bytes` will be written.
    pub fn count(self: Self) u64 {
        return switch (self.length) {
            .unlimited => self.bytes.len,
            .bytes => |wanted| @min(wanted, self.bytes.len),
        };
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "write options count honours the length cap" {
    const unlimited: mod.WriteOptions = .{ .bytes = "hello" };
    try std.testing.expectEqual(5, unlimited.count());

    const capped: mod.WriteOptions = .{ .bytes = "hello", .length = .{ .bytes = 3 } };
    try std.testing.expectEqual(3, capped.count());

    const over: mod.WriteOptions = .{ .bytes = "hello", .length = .{ .bytes = 99 } };
    try std.testing.expectEqual(5, over.count());
}
