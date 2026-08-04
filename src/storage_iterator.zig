const mod = @import("module.zig");

/// A walk in progress, over whichever backend opened it.
///
/// Union rather than a vtable for the same reason as `Backend`. Each variant owns
/// its backend's iterator by value, so closing the union closes the real walk.
pub const StorageIterator = union(mod.Scheme) {
    const Self = @This();

    file: mod.FileIterator,
    memory: mod.MemoryIterator,
    /// Container addresses resolve to real paths, so their walk is the file walk.
    container: mod.FileIterator,
    /// Bundle resources resolve to real paths, so their walk is the file walk.
    bundle: mod.FileIterator,

    /// The next asset's URL, borrowed until `close`, or null when exhausted.
    /// - Returns: The next URL, borrowed until the following call, or null when exhausted.
    pub fn next(self: *Self) mod.StorageError!?[]const u8 {
        return switch (self.*) {
            .file, .container, .bundle => |*iterator| iterator.next(),
            .memory => |*iterator| iterator.next(),
        };
    }

    /// Release the walk. Always safe to call, and required even on an abandoned
    /// walk — a live backend iterator may hold an open directory handle.
    pub fn close(self: *Self) void {
        switch (self.*) {
            .file, .container, .bundle => |*iterator| iterator.close(),
            .memory => |*iterator| iterator.close(),
        }
    }
};
