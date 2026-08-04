const std = @import("std");
const log = std.log.scoped(.zigstorage_file_iterator);
const mod = @import("module.zig");

/// Walks the regular files beneath a directory on disk.
///
/// Unlike the memory backend's snapshot, this holds a live `Dir.Walker`, so
/// entries created or removed mid-walk may or may not appear. That divergence is
/// inherited from the Swift package, where disk enumerates the real filesystem
/// while memory filters a dictionary.
///
/// The walker's entry paths are invalidated on every `next`, so each URL is
/// rebuilt into an owned buffer that stays valid exactly as long as the iterator
/// contract promises: until the following `next` or `close`.
pub const FileIterator = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    io: std.Io,
    /// The directory being walked; held open for the iterator's life.
    dir: std.Io.Dir,
    walker: std.Io.Dir.Walker,
    /// Absolute path of `dir`, the base every yielded URL is built from.
    base: []const u8,
    /// Storage for the URL handed out by the current `next`.
    current: std.ArrayList(u8) = .empty,

    /// The next regular file's URL, borrowed until the following call.
    /// - Returns: The next URL, borrowed until the following call, or null when exhausted.
    pub fn next(self: *Self) mod.StorageError!?[]const u8 {
        while (true) {
            const entry = self.walker.next(self.io) catch |err| {
                log.debug("{s}:{d} :: walk failed [{t}]", .{ @src().file, @src().line, err });
                return mod.FileBackend.mapError(err);
            } orelse return null;
            // Directories are structure, not assets — only regular files are
            // enumerated, matching the Swift package.
            if (entry.kind != .file) continue;

            self.current.clearRetainingCapacity();
            try self.current.appendSlice(self.allocator, "file://");
            try self.current.appendSlice(self.allocator, self.base);
            if (!std.mem.endsWith(u8, self.base, "/")) {
                try self.current.appendSlice(self.allocator, "/");
            }
            try self.current.appendSlice(self.allocator, entry.path);
            return self.current.items;
        }
    }

    /// End the walk and release its resources.
    pub fn close(self: *Self) void {
        self.current.deinit(self.allocator);
        self.walker.deinit();
        self.dir.close(self.io);
        self.allocator.free(self.base);
    }
};
