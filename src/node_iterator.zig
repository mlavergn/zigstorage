const std = @import("std");
const log = std.log.scoped(.zigstorage_node_iterator);
const mod = @import("module.zig");

/// A live walk over a directory on disk.
///
/// Unlike a snapshot, this holds an open `Dir.Walker`, so entries created or
/// removed mid-walk may or may not appear. That divergence is inherited from the
/// Swift package, where disk enumerates the real filesystem while memory filters a
/// dictionary.
///
/// The walker's entry paths are invalidated on every `next`, so each URL is rebuilt
/// into an owned buffer that stays valid exactly as long as the iterator contract
/// promises: until the following `next` or `close`.
const DiskWalk = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    io: std.Io,
    /// The directory being walked; held open for the walk's life.
    dir: std.Io.Dir,
    walker: std.Io.Dir.Walker,
    /// Absolute path of `dir`, the base every yielded URL is built from.
    base: []const u8,
    /// Storage for the URL handed out by the current `next`.
    current: std.ArrayList(u8) = .empty,

    /// Advance the walk to the next regular file, skipping directories.
    ///
    /// - Returns: The next URL, borrowed only until the following call or `close`,
    ///   or null once the walk is exhausted.
    fn next(self: *Self) mod.StorageError!?[]const u8 {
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
    fn close(self: *Self) void {
        self.current.deinit(self.allocator);
        self.walker.deinit();
        self.dir.close(self.io);
        self.allocator.free(self.base);
    }
};

/// The matching keys as they stood when the walk opened.
///
/// Taken under a shared lock that is released before the first `next` — the lock is
/// never held across an `Io` operation, and a caller that abandons the walk cannot
/// stall writers. The consequence, matching the Swift package, is that the walk
/// reflects the store as it was at `open`.
const Snapshot = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    urls: [][]const u8,
    index: usize = 0,

    /// Advance the walk by one asset.
    ///
    /// Cannot fail, which is why it carries no error union: every key was already
    /// collected when the walk opened, so there is nothing left to go wrong.
    ///
    /// - Returns: The next URL, borrowed until `close`, or null once exhausted.
    fn next(self: *Self) ?[]const u8 {
        if (self.index >= self.urls.len) return null;
        defer self.index += 1;
        return self.urls[self.index];
    }

    /// End the walk and release its resources.
    fn close(self: *Self) void {
        for (self.urls) |url| self.allocator.free(url);
        self.allocator.free(self.urls);
        self.urls = &.{};
        self.index = 0;
    }
};

/// A walk in progress over the assets beneath a `Node`.
///
/// Two shapes, not four: a scheme that resolves to real paths walks the filesystem,
/// and `memory://` walks a snapshot. `container://` and `bundle://` resolve to real
/// paths, so they are disk walks with nothing of their own to add — keying this
/// union by scheme would carry four tags for two behaviours.
///
/// A union rather than a vtable for the same reason as `Backend`: dispatch is a
/// `switch` with no allocation and no indirect call. Each variant owns its walk by
/// value, so closing the union closes the real walk.
pub const NodeIterator = union(enum) {
    const Self = @This();

    /// A live walk over the filesystem, for every scheme that resolves to a path.
    disk: DiskWalk,
    /// A snapshot of the in-memory store.
    snapshot: Snapshot,

    /// Advance the walk by one asset.
    ///
    /// - Returns: The next URL, borrowed only until the following call or `close`,
    ///   or null once the walk is exhausted.
    pub fn next(self: *Self) mod.StorageError!?[]const u8 {
        return switch (self.*) {
            .disk => |*walk| walk.next(),
            .snapshot => |*snapshot| snapshot.next(),
        };
    }

    /// Release the walk. Always safe to call, and required even on an abandoned
    /// walk — a disk walk holds an open directory handle.
    pub fn close(self: *Self) void {
        switch (self.*) {
            inline else => |*walk| walk.close(),
        }
    }
};
