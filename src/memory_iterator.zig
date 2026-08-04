// zlint-disable useless-error-return
// `next` cannot fail for an in-memory snapshot, but the error union is the
// iterator contract: `FileIterator.next` does fail, `StorageIterator` dispatches
// to both, and the conformance suite calls `try it.next()` against whichever
// backend it was instantiated with. Dropping it here would break that uniformity.

const std = @import("std");
const mod = @import("module.zig");

/// Walks the assets stored under a directory address.
///
/// The matching keys are snapshotted when the iterator opens, under a shared lock
/// that is released before the first `next` — the lock is never held across an
/// `Io` operation, and a caller that abandons the walk cannot stall writers.
/// The consequence, matching the Swift package, is that the walk reflects the
/// store as it was at `open`.
pub const MemoryIterator = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    urls: [][]const u8,
    index: usize = 0,

    /// The next asset's URL, borrowed until `close`, or null when exhausted.
    /// - Returns: The next URL, borrowed until the following call, or null when exhausted.
    pub fn next(self: *Self) mod.StorageError!?[]const u8 {
        if (self.index >= self.urls.len) return null;
        defer self.index += 1;
        return self.urls[self.index];
    }

    /// End the walk and release its resources.
    pub fn close(self: *Self) void {
        for (self.urls) |url| self.allocator.free(url);
        self.allocator.free(self.urls);
        self.urls = &.{};
        self.index = 0;
    }
};
