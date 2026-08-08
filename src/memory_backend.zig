const std = @import("std");
const log = std.log.scoped(.zigstorage_memory_backend);
const mod = @import("module.zig");

/// A stored in-memory asset: its bytes and the attributes carried alongside them.
///
/// Attributes live in the cache *value*, not on the key, so every point operation
/// is an O(1) lookup rather than a scan for the stored key.
const MemoryEntry = struct {
    const Self = @This();

    /// The stored bytes. An `ArrayList` so `append`, `write`, and `truncate`
    /// mutate in place — the copy-on-write choreography the Swift package needs is
    /// simply not a concern here.
    data: std.ArrayList(u8),

    /// The decoded path, kept so enumeration can prefix-match without reparsing
    /// the URL of every entry.
    path: []const u8,

    /// MIME type, from the caller or inferred from the URL at store time.
    content_type: []const u8,

    /// Opaque entity tag, bumped on every mutation.
    etag: []const u8,

    /// Creation time, Unix seconds, preserved across overwrites.
    created: i64,

    /// Last-modified time, Unix seconds.
    modified: i64,

    /// Release the entry's bytes and attribute strings.
    ///
    /// - `allocator`: Allocator the value was taken from.
    fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.data.deinit(allocator);
        allocator.free(self.path);
        allocator.free(self.content_type);
        allocator.free(self.etag);
    }
};

/// The `memory://` backend: a map of URL to bytes under a reader-writer lock.
///
/// Virtual and S3-like rather than disk-like — directories are implicit prefixes,
/// so an empty directory cannot exist. The cache never evicts; it is a store, not
/// a cache, and a process that keeps writing without removing grows without bound.
/// That is the Swift package's behaviour and is deliberate.
///
/// Unlike the file backend, every mutation populates the passed node's attributes
/// in place, because the bytes and attributes are already in hand under the lock.
pub const MemoryBackend = struct {
    const Self = @This();

    /// The scheme this backend owns.
    pub const scheme: mod.Scheme = .memory;

    allocator: std.mem.Allocator,
    /// Guards `cache`, `sequence`, and `staged`. `std.Io.RwLock`, never
    /// `std.Thread.RwLock` — the thread lock parks an OS thread and would stall a
    /// fiber scheduler.
    lock: std.Io.RwLock = .init,
    /// Stored assets, keyed by the owned URL text.
    cache: std.StringHashMapUnmanaged(MemoryEntry) = .empty,
    /// Source of monotonically increasing entity tags.
    sequence: u64 = 0,
    /// Contents being staged by an open session, or null when none is open.
    ///
    /// Held outside `cache` so nothing a session writes is visible to a reader
    /// until `save` commits it, and under `lock` like everything else — two
    /// concurrent appends into one session would otherwise race the buffer's
    /// length against its capacity and write past the allocation.
    staged: ?std.ArrayList(u8) = null,

    /// Create an empty store.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - Returns: The initialised value.
    pub fn init(allocator: std.mem.Allocator) Self {
        return .{ .allocator = allocator };
    }

    /// Release every stored asset, discarding any staged replacement.
    pub fn deinit(self: *Self) void {
        // Unlocked, unlike `close`: the backend is being destroyed, so anything
        // still holding a reference is a caller error no lock could rescue.
        self.discard();
        var entries = self.cache.iterator();
        while (entries.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.allocator);
        }
        self.cache.deinit(self.allocator);
    }

    /// Begin a replacement of `node`, staged until `save` commits it.
    ///
    /// The staged contents start empty: this is a replacement, not an edit of what
    /// is already there. Nothing is visible to a reader until `save` commits it, and
    /// the previous contents stand until then.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to replace.
    pub fn open(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        if (node.isDirectory()) return mod.StorageError.NotADirectory;

        try self.lockExclusive(io);
        defer self.lock.unlock(io);

        if (self.staged != null) {
            log.debug("{s}:{d} :: already open [{s}]", .{ @src().file, @src().line, node.url });
            return mod.StorageError.Permanent;
        }
        self.staged = .empty;
    }

    /// End the write session without committing it, leaving the asset untouched.
    ///
    /// Whatever was staged is discarded; nothing here can overwrite the asset. Does
    /// nothing when no session is open, so it is safe to call unconditionally.
    ///
    /// Waits for any session operation already running, so it cannot pull the
    /// staged buffer out from under one. A cancelled wait leaves the session open
    /// rather than discarding it unguarded; `deinit` releases it either way.
    ///
    /// - `io`: I/O implementation the operation runs under.
    pub fn close(self: *Self, io: std.Io) void {
        self.lockExclusive(io) catch return;
        defer self.lock.unlock(io);
        self.discard();
    }

    /// Whether a replacement is staged and awaiting `save`.
    ///
    /// Advisory: unlocked, and stale the moment it returns even if it were not,
    /// since another operation may commit or discard the session immediately after.
    ///
    /// - Returns: Whether a session is open.
    pub fn isOpen(self: *const Self) bool {
        return self.staged != null;
    }

    /// Read up to `range` bytes. The result is zero-based regardless of `range`,
    /// and is owned by the caller.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to read.
    /// - `range`: The byte range to read; defaults to the whole asset.
    /// - Returns: The bytes read, zero-based and owned by the caller.
    pub fn read(self: *Self, io: std.Io, node: *mod.Node, range: mod.Range) mod.StorageError![]u8 {
        if (node.isDirectory()) return mod.StorageError.NotADirectory;

        try self.lockShared(io);
        defer self.lock.unlockShared(io);

        const entry = self.cache.getPtr(node.url) orelse return mod.StorageError.NotFound;
        const clamped = range.clamp(entry.data.items.len);
        const start: usize = @intCast(clamped.start);
        const count: usize = @intCast(clamped.count);
        return self.allocator.dupe(u8, entry.data.items[start..][0..count]);
    }

    /// Write up to `range` bytes into `writer`, without materialising a copy.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to stream.
    /// - `writer`: Where the bytes are written.
    /// - `range`: The byte range to stream; defaults to the whole asset.
    pub fn streamTo(self: *Self, io: std.Io, node: *mod.Node, writer: *std.Io.Writer, range: mod.Range) mod.StorageError!void {
        if (node.isDirectory()) return mod.StorageError.NotADirectory;

        try self.lockShared(io);
        defer self.lock.unlockShared(io);

        const entry = self.cache.getPtr(node.url) orelse return mod.StorageError.NotFound;
        const clamped = range.clamp(entry.data.items.len);
        const start: usize = @intCast(clamped.start);
        const count: usize = @intCast(clamped.count);
        writer.writeAll(entry.data.items[start..][0..count]) catch |err| {
            log.debug("{s}:{d} :: stream failed [{t}]", .{ @src().file, @src().line, err });
            return mod.StorageError.Permanent;
        };
    }

    /// Overwrite bytes at `offset`, extending the asset if the write runs past the
    /// end. The asset must exist, and the offset must be within it.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to overwrite.
    /// - `bytes`: The contents to lay down.
    /// - `offset`: Where the overwrite starts.
    /// - `length`: How much of `bytes` to use.
    pub fn write(self: *Self, io: std.Io, node: *mod.Node, bytes: []const u8, offset: u64, length: u64) mod.StorageError!void {
        if (node.isDirectory()) return mod.StorageError.NotADirectory;

        // Read before the lock is taken: the clock is reached through `Io`, and a
        // lock is never held across an `Io` operation.
        const now = Self.nowSeconds(io);
        try self.lockExclusive(io);
        defer self.lock.unlock(io);

        if (self.staged) |*staged| {
            const start: usize = @intCast(offset);
            if (start > staged.items.len) {
                log.debug("{s}:{d} :: staged write offset {d} beyond end {d}", .{
                    @src().file, @src().line, start, staged.items.len,
                });
                return mod.StorageError.Permanent;
            }
            const count = mod.Range.cap(length, bytes.len);
            const end = start + count;
            if (end > staged.items.len) try staged.resize(self.allocator, end);
            @memcpy(staged.items[start..end], bytes[0..count]);
            return;
        }

        const entry = self.cache.getPtr(node.url) orelse return mod.StorageError.NotFound;
        const start: usize = @intCast(offset);
        if (start > entry.data.items.len) {
            log.debug("{s}:{d} :: write offset {d} beyond end {d}", .{
                @src().file, @src().line, start, entry.data.items.len,
            });
            return mod.StorageError.Permanent;
        }

        const count = mod.Range.cap(length, bytes.len);
        const end = start + count;
        if (end > entry.data.items.len) {
            try entry.data.resize(self.allocator, end);
        }
        @memcpy(entry.data.items[start..end], bytes[0..count]);
        try self.refresh(now, node, entry);
    }

    /// Append to the end of an asset that must already exist.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to extend.
    /// - `bytes`: The bytes to append.
    pub fn append(self: *Self, io: std.Io, node: *mod.Node, bytes: []const u8) mod.StorageError!void {
        if (node.isDirectory()) return mod.StorageError.NotADirectory;

        // Read before the lock is taken: the clock is reached through `Io`, and a
        // lock is never held across an `Io` operation.
        const now = Self.nowSeconds(io);
        try self.lockExclusive(io);
        defer self.lock.unlock(io);

        if (self.staged) |*staged| {
            return staged.appendSlice(self.allocator, bytes);
        }

        const entry = self.cache.getPtr(node.url) orelse return mod.StorageError.NotFound;
        try entry.data.appendSlice(self.allocator, bytes);
        try self.refresh(now, node, entry);
    }

    /// Shrink an asset to at most `length` bytes. Never extends: a length at or
    /// past the current size is a no-op.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to shrink.
    /// - `length`: The size to shrink to.
    pub fn truncate(self: *Self, io: std.Io, node: *mod.Node, length: u64) mod.StorageError!void {
        if (node.isDirectory()) return mod.StorageError.NotADirectory;

        // Read before the lock is taken: the clock is reached through `Io`, and a
        // lock is never held across an `Io` operation.
        const now = Self.nowSeconds(io);
        try self.lockExclusive(io);
        defer self.lock.unlock(io);

        if (self.staged) |*staged| {
            staged.shrinkRetainingCapacity(mod.Range.cap(length, staged.items.len));
            return;
        }

        const entry = self.cache.getPtr(node.url) orelse return mod.StorageError.NotFound;
        const target = mod.Range.cap(length, entry.data.items.len);
        entry.data.shrinkRetainingCapacity(target);
        try self.refresh(now, node, entry);
    }

    /// Commit a staged replacement, or do nothing when none is staged.
    ///
    /// With a session open this is the commit point: the staged contents replace the
    /// asset in one step, so a reader sees the previous contents or the new ones and
    /// never a partial asset.
    ///
    /// With no session open it succeeds without acting. Nothing here outlives the
    /// process, so no write can ever be pending — not even the asset's existence is
    /// checked, because nothing about the answer depends on it. That keeps a caller
    /// iterating mixed schemes from special-casing `memory://`.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to commit.
    pub fn save(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        // Read before the lock is taken: the clock is reached through `Io`, and a
        // lock is never held across an `Io` operation.
        const now = Self.nowSeconds(io);
        try self.lockExclusive(io);
        defer self.lock.unlock(io);

        if (self.staged == null) return;

        var staged = self.staged.?;
        // Cleared up front so every exit below ends the session exactly once.
        self.staged = null;
        errdefer staged.deinit(self.allocator);

        // One swap under the lock, so a reader sees the previous contents or the new
        // ones and never a partial asset. The staged buffer is handed over rather
        // than copied — the session already built the whole body, and copying it
        // would hold two of them at once. An existing entry is refilled rather than
        // re-inserted: `put` would replace the value and strand the old key.
        if (self.cache.getPtr(node.url)) |existing| {
            existing.data.deinit(self.allocator);
            existing.data = staged;
            staged = .empty;
            return self.refresh(now, node, existing);
        }
        const owned = staged;
        staged = .empty;
        try self.insert(now, node, owned);
    }

    /// Open a walk over every asset stored beneath the address.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory whose contents are walked.
    /// - Returns: An open walk; the caller must close it.
    pub fn enumerate(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!mod.NodeIterator {
        const prefix = try self.directoryPrefix(node);
        defer self.allocator.free(prefix);

        var urls: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (urls.items) |url| self.allocator.free(url);
            urls.deinit(self.allocator);
        }

        {
            try self.lockShared(io);
            defer self.lock.unlockShared(io);

            var entries = self.cache.iterator();
            while (entries.next()) |entry| {
                if (!std.mem.startsWith(u8, entry.value_ptr.path, prefix)) continue;
                try urls.append(self.allocator, try self.allocator.dupe(u8, entry.key_ptr.*));
            }
        }

        return .{ .snapshot = .{
            .allocator = self.allocator,
            .urls = try urls.toOwnedSlice(self.allocator),
        } };
    }

    /// Copy the stored attributes onto the node. An implicit directory exists but
    /// has no attributes of its own.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset whose attributes are filled in.
    pub fn fetchAttributes(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        try self.lockShared(io);
        defer self.lock.unlockShared(io);

        if (self.cache.getPtr(node.url)) |entry| {
            return self.populate(node, entry);
        }

        // Only a miss needs the implicit-directory scan, so neither the allocation
        // nor the walk over every entry lands on the hot path.
        const prefix = try self.directoryPrefix(node);
        defer self.allocator.free(prefix);
        if (self.hasPrefixLocked(prefix)) return;
        return mod.StorageError.NotFound;
    }

    /// Delete an asset, failing if it is not there.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to delete.
    pub fn remove(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        if (node.isDirectory()) return mod.StorageError.NotADirectory;

        try self.lockExclusive(io);
        defer self.lock.unlock(io);

        const removed = self.cache.fetchRemove(node.url) orelse return mod.StorageError.NotFound;
        self.allocator.free(removed.key);
        var entry = removed.value;
        entry.deinit(self.allocator);
    }

    /// Whether an asset or an implicit-prefix directory exists at the address.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset or directory to test for.
    /// - Returns: Whether anything exists at the address.
    pub fn exists(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!bool {
        try self.lockShared(io);
        defer self.lock.unlockShared(io);

        if (self.cache.contains(node.url)) return true;

        // Only a miss needs the implicit-directory scan, so neither the allocation
        // nor the walk over every entry lands on the hot path.
        const prefix = try self.directoryPrefix(node);
        defer self.allocator.free(prefix);
        return self.hasPrefixLocked(prefix);
    }

    /// End any open session, discarding whatever it staged. Called with the write
    /// lock held, or from `deinit` where there is nothing left to contend with.
    fn discard(self: *Self) void {
        if (self.staged) |*staged| staged.deinit(self.allocator);
        self.staged = null;
    }

    /// Take the write lock, mapping cancellation onto the storage error set.
    ///
    /// - `io`: I/O implementation the operation runs under.
    fn lockExclusive(self: *Self, io: std.Io) mod.StorageError!void {
        self.lock.lock(io) catch return mod.StorageError.Cancelled;
    }

    /// Take the read lock, mapping cancellation onto the storage error set.
    ///
    /// - `io`: I/O implementation the operation runs under.
    fn lockShared(self: *Self, io: std.Io) mod.StorageError!void {
        self.lock.lockShared(io) catch return mod.StorageError.Cancelled;
    }

    /// Store a new entry, taking ownership of `data`.
    ///
    /// Ownership transfers only if this succeeds; on any failure `data` is released
    /// here and nothing reaches the store.
    ///
    /// - `now`: Wall-clock time the entry is stamped with, read before the lock
    ///   was taken.
    /// - `node`: The asset being stored, whose attributes are filled in.
    /// - `data`: The contents to take ownership of.
    fn insert(self: *Self, now: i64, node: *mod.Node, data: std.ArrayList(u8)) mod.StorageError!void {
        var owned = data;
        errdefer owned.deinit(self.allocator);

        const key = try self.allocator.dupe(u8, node.url);
        errdefer self.allocator.free(key);

        const path = try self.allocator.dupe(u8, node.path());
        errdefer self.allocator.free(path);

        const content_type = try self.allocator.dupe(u8, node.effectiveContentType());
        errdefer self.allocator.free(content_type);

        self.sequence += 1;
        const etag = try std.fmt.allocPrint(self.allocator, "{d}", .{self.sequence});
        errdefer self.allocator.free(etag);

        const entry: MemoryEntry = .{
            .data = owned,
            .path = path,
            .content_type = content_type,
            .etag = etag,
            .created = now,
            .modified = now,
        };

        // Filled from the entry before it is stored, so that the insert is the last
        // step that can fail. Populating afterwards would leave a failure unable to
        // unwind: the errdefers above would release memory the store now points at.
        try self.populate(node, &entry);
        try self.cache.put(self.allocator, key, entry);
    }

    /// Refresh size, etag, and modification time after a mutation, then copy the
    /// attributes onto the node. Called with the write lock held.
    ///
    /// Takes the time rather than reading it, because the caller holds the lock and
    /// the clock is reached through `Io`.
    ///
    /// - `now`: Wall-clock time to stamp, read before the lock was taken.
    /// - `node`: The asset whose attributes are refreshed.
    /// - `entry`: The stored entry to copy from.
    fn refresh(self: *Self, now: i64, node: *mod.Node, entry: *MemoryEntry) mod.StorageError!void {
        self.sequence += 1;
        const etag = try std.fmt.allocPrint(self.allocator, "{d}", .{self.sequence});
        self.allocator.free(entry.etag);
        entry.etag = etag;
        entry.modified = now;
        try self.populate(node, entry);
    }

    /// Copy an entry's attributes onto the node, honouring the in-place contract.
    ///
    /// - `node`: The asset the attributes are copied onto.
    /// - `entry`: The stored entry to copy from.
    fn populate(self: *Self, node: *mod.Node, entry: *const MemoryEntry) mod.StorageError!void {
        _ = self;
        node.size = entry.data.items.len;
        node.created = entry.created;
        node.modified = entry.modified;
        try node.setContentType(entry.content_type);
        try node.setEtag(entry.etag);
    }

    /// The path prefix matching everything stored *under* the address, and nothing
    /// merely sharing a name with it.
    ///
    /// - `node`: The directory address.
    /// - Returns: The prefix, owned by the caller.
    fn directoryPrefix(self: *Self, node: *mod.Node) mod.StorageError![]const u8 {
        const path = node.path();
        if (std.mem.endsWith(u8, path, "/")) return self.allocator.dupe(u8, path);
        return std.fmt.allocPrint(self.allocator, "{s}/", .{path});
    }

    /// Whether any stored asset lies under `prefix`. Called with a lock held.
    ///
    /// - `prefix`: The path prefix to match.
    /// - Returns: Whether any stored asset lies under the prefix.
    fn hasPrefixLocked(self: *Self, prefix: []const u8) bool {
        var entries = self.cache.valueIterator();
        while (entries.next()) |entry| {
            if (std.mem.startsWith(u8, entry.path, prefix)) return true;
        }
        return false;
    }

    /// Read the current wall-clock time.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - Returns: The time in Unix seconds.
    fn nowSeconds(io: std.Io) i64 {
        const timestamp = std.Io.Clock.real.now(io);
        return @intCast(@divTrunc(timestamp.nanoseconds, std.time.ns_per_s));
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "memory backend passes the conformance suite" {
    const allocator = std.testing.allocator;
    var backend = mod.MemoryBackend.init(allocator);
    defer backend.deinit();

    try mod.Conformance.runAll(mod.MemoryBackend, &backend, allocator, std.testing.io, "memory://");
}

test "memory backend populates node attributes on every write" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var backend = mod.MemoryBackend.init(allocator);
    defer backend.deinit();

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///attrs.json");
    defer node.deinit();

    try backend.open(io, &node);

    try backend.append(io, &node, "{}");

    try backend.save(io, &node);
    try std.testing.expectEqual(@as(?u64, 2), node.size);
    try std.testing.expectEqualStrings("application/json", node.content_type.?);
    const first_etag = try allocator.dupe(u8, node.etag.?);
    defer allocator.free(first_etag);

    try backend.append(io, &node, "  ");
    try std.testing.expectEqual(@as(?u64, 4), node.size);
    // The etag must move on every mutation, or change detection is a lie.
    try std.testing.expect(!std.mem.eql(u8, first_etag, node.etag.?));
}

test "memory backend keeps creation time across overwrites" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var backend = mod.MemoryBackend.init(allocator);
    defer backend.deinit();

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///stable.bin");
    defer node.deinit();

    try backend.open(io, &node);

    try backend.append(io, &node, "one");

    try backend.save(io, &node);
    const created = node.created.?;

    try backend.open(io, &node);

    try backend.append(io, &node, "two");

    try backend.save(io, &node);
    try std.testing.expectEqual(created, node.created.?);
}

test "memory backend serialises concurrent appends into one session" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var node = try mod.Node.init(allocator, io, .{ .block = .empty }, "memory:///contended.bin");
    defer node.deinit();

    try node.open();

    const Worker = struct {
        /// Hammer one session from a task of its own.
        ///
        /// - `target`: The node every task appends to.
        fn run(target: *mod.Node) void {
            var index: usize = 0;
            while (index < 500) : (index += 1) target.append("x") catch {};
        }
    };

    // Every task shares one node, so they all land in the same staged buffer. Before
    // the session came under the lock this tripped `appendSliceAssumeCapacity`'s
    // capacity assert — and in a release build wrote past the allocation.
    var group: std.Io.Group = .init;
    var workers: usize = 0;
    while (workers < 8) : (workers += 1) {
        group.concurrent(io, Worker.run, .{&node}) catch Worker.run(&node);
    }
    group.await(io) catch group.cancel(io);

    try node.save();

    // Interleaving is the caller's problem; not losing bytes is the library's.
    const bytes = try node.read(.all);
    defer allocator.free(bytes);
    try std.testing.expectEqual(8 * 500, bytes.len);
    for (bytes) |byte| try std.testing.expectEqual('x', byte);
}

test "memory backend never evicts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var backend = mod.MemoryBackend.init(allocator);
    defer backend.deinit();

    var index: usize = 0;
    while (index < 64) : (index += 1) {
        var buffer: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&buffer, "memory:///bulk/{d}.bin", .{index});
        var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, url);
        defer node.deinit();
        try backend.open(io, &node);
        try backend.append(io, &node, "x");
        try backend.save(io, &node);
    }

    var root = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///bulk/");
    defer root.deinit();
    var iterator = try backend.enumerate(io, &root);
    defer iterator.close();

    var seen: usize = 0;
    while (try iterator.next()) |_| seen += 1;
    try std.testing.expectEqual(64, seen);
}
