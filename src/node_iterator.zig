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
    current: std.Io.Writer.Allocating,

    /// Advances the walk to the next regular file, skipping directories.
    ///
    /// Directories are structure rather than assets, so only regular files are
    /// yielded. Because the walk is live, an entry created or removed after it opened
    /// may or may not appear. The URL handed back is rebuilt into the walk's own
    /// buffer on every call, so it is invalidated by the following `next` or `close`
    /// and must be copied to outlive either. A failure to read the directory is
    /// reported as the closest storage error and ends the walk.
    ///
    /// - Returns: The next URL, borrowed until the following call, or null when done.
    fn next(self: *Self) mod.StorageError!?[]const u8 {
        while (true) {
            const entry = self.walker.next(self.io) catch |err| {
                log.debug("{s}:{d} :: walk failed [{t}]", .{ @src().file, @src().line, err });
                return mod.FileBackend.mapError(err);
            } orelse return null;
            // Directories are structure, not assets — only regular files are
            // enumerated, matching the Swift package.
            if (entry.kind != .file) {
                continue;
            }
            // A session's staging or a lock file, not an asset.
            if (mod.FileBackend.isSidecarName(entry.basename)) {
                continue;
            }

            self.current.clearRetainingCapacity();
            Self.writeUrl(&self.current.writer, self.base, entry.path) catch {
                return mod.StorageError.OutOfMemory;
            };
            return self.current.written();
        }
    }

    /// Ends the walk and releases its resources.
    ///
    /// Required even on an abandoned walk: this variant holds an open directory
    /// handle, which nothing else will close.
    fn close(self: *Self) void {
        self.current.deinit();
        self.walker.deinit();
        self.dir.close(self.io);
        self.allocator.free(self.base);
    }

    /// Writes the canonical `file://` URL addressing `path` beneath `base`.
    ///
    /// The result parses back to the file it names, whatever the file is called,
    /// and spells the address exactly as the `Node` built from it will — same
    /// default authority, same encoding rule. Anything else would make a walk yield
    /// URLs that compare unequal to the nodes they produce.
    ///
    /// Encoding matters because a filename is arbitrary bytes while a URL is not:
    /// an unescaped `#` or `?` would be read as the start of a fragment or a query
    /// and silently truncate the address, and an unescaped `%` would be read as an
    /// escape. Separators are left alone so the path keeps its structure.
    ///
    /// - `writer`: Where the URL is written.
    /// - `base`: Absolute path of the directory being walked.
    /// - `path`: The entry's path, relative to `base`.
    fn writeUrl(writer: *std.Io.Writer, base: []const u8, path: []const u8) std.Io.Writer.Error!void {
        try writer.writeAll("file://");
        // Segment by segment through the rule `initPath` uses, so a Windows walk's
        // `\\` separates as it does there — escaped whole, `sub\\f.txt` decoded into a
        // name that no node built from the same file would carry. A UNC base names
        // its server in the authority, as `initPath` spells it.
        const unc = if (mod.Platform.is_windows) mod.NodeUrl.uncPath(base) else null;
        const host = if (unc) |found| found.server else mod.NodeUrl.default_host;
        const root = if (unc) |found| found.rest else base;
        try writer.writeAll(host);
        _ = try mod.NodeUrl.writeSegments(writer, root, mod.Platform.is_windows);
        _ = try mod.NodeUrl.writeSegments(writer, path, mod.Platform.is_windows);
    }
};

/// The matching URLs as they stood when the walk opened.
///
/// Two producers fill one: `memory://`'s `enumerate`, and every scheme's `list`,
/// whose one level of children is bounded enough to collect up front. For
/// `memory://` the snapshot is taken under a shared lock that is released before the first `next` — the lock is
/// never held across an `Io` operation, and a caller that abandons the walk cannot
/// stall writers. The consequence, matching the Swift package, is that the walk
/// reflects the store as it was at `open`.
const Snapshot = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    urls: [][]const u8,
    index: usize = 0,

    /// Advances the walk by one asset.
    ///
    /// Cannot fail, which is why it carries no error union: every key was already
    /// collected when the walk opened, so there is nothing left to go wrong.
    ///
    /// - Returns: The next URL, borrowed until `close`, or null once exhausted.
    fn next(self: *Self) ?[]const u8 {
        if (self.index >= self.urls.len) {
            return null;
        }
        defer self.index += 1;
        return self.urls[self.index];
    }

    /// Ends the walk and releases its resources.
    ///
    /// Frees the snapshot taken at `open`: the keys were copied so the store's
    /// lock could be released before the first `next`, and this is what pays for
    /// that copy.
    fn close(self: *Self) void {
        for (self.urls) |url| {
            self.allocator.free(url);
        }
        self.allocator.free(self.urls);
        self.urls = &.{};
        self.index = 0;
    }
};

/// A walk in progress over the assets beneath a `Node`.
///
/// Two shapes, not four: a scheme that resolves to real paths walks the filesystem,
/// and `memory://` walks a snapshot. A `list` is always a snapshot, whatever the
/// scheme, since it reads one directory level rather than a tree. `container://` and `bundle://` resolve to real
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

    /// Advances the walk by one asset.
    ///
    /// Opened by `enumerate`, yields every asset beneath the address, recursively;
    /// opened by `list`, yields each immediate child, directories included. Either
    /// way in no guaranteed order. The URL is borrowed rather than owned, and a disk walk
    /// reuses one buffer for it, so a caller keeping a URL past the following call
    /// must copy it. Reading the underlying directory can fail part-way through a
    /// disk walk; a snapshot walk cannot fail.
    ///
    /// - Returns: The next URL, borrowed until the following call, or null when done.
    pub fn next(self: *Self) mod.StorageError!?[]const u8 {
        return switch (self.*) {
            .disk => |*walk| walk.next(),
            .snapshot => |*snapshot| snapshot.next(),
        };
    }

    /// Releases the walk and everything it holds.
    ///
    /// Required even on a walk abandoned part-way, because a disk walk holds an open
    /// directory handle that nothing else will close. Always safe to call, and every
    /// URL previously yielded is invalid afterwards.
    pub fn close(self: *Self) void {
        switch (self.*) {
            inline else => |*walk| walk.close(),
        }
    }
};
