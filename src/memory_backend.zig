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

    /// Releases the entry's bytes and attribute strings.
    ///
    /// Takes the allocator rather than holding one: an entry is owned by the map,
    /// so the map is what knows where its memory came from.
    ///
    /// - `allocator`: Allocator the value was taken from.
    fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        self.data.deinit(allocator);
        allocator.free(self.path);
        allocator.free(self.content_type);
        allocator.free(self.etag);
    }
};

/// One entry's new identity while a directory move is being applied.
///
/// Collected in full before the map is touched, because the rewrite has to be
/// atomic: every fallible step happens while building this list, so applying it
/// cannot fail part-way and leave a tree half under each address.
const MovedKey = struct {
    /// The key the entry is stored under now, borrowed from the map.
    from: []const u8,
    /// The key it moves to, drawn from the store allocator and handed to the map.
    to: []const u8,
    /// The decoded path behind `to`, drawn from the store allocator.
    path: []const u8,
    /// The entry's new tag, drawn from the store allocator.
    ///
    /// Allocated during collection rather than while applying, because applying
    /// must not be able to fail — an entry left without a tag it could allocate
    /// would be an entry the rewrite could not finish.
    etag: []const u8,
};

/// The `memory://` backend: a map of URL to bytes under a reader-writer lock.
///
/// Virtual and S3-like rather than disk-like — directories are implicit prefixes,
/// so an empty directory cannot exist. The cache never evicts; it is a store, not
/// a cache, and a process that keeps writing without removing grows without bound.
/// That is the Swift package's behaviour and is deliberate.
///
/// **The assets are shared; the session is not.** The map, the lock, and the
/// allocator behind them are container-level statics, so every node in the
/// process sees the same assets — a node owns its backend, but not the bytes.
/// `staged` is an ordinary field, because a session belongs to the node that
/// opened it: sharing it would make one node's `open` fail while another held a
/// session, and one node's `close` discard another's staged contents. That
/// mirrors `file://`, where the temp file is per node and the filesystem is
/// shared.
///
/// **The static allocator is not the node's.** The assets outlive every node, so
/// anything the map keeps is drawn from `store_allocator` instead. That split is
/// the discipline of this file: `self.allocator` for what a caller frees,
/// `Self.store_allocator` for what the map keeps.
///
/// Unlike the file backend, every mutation populates the passed node's attributes
/// in place, because the bytes and attributes are already in hand under the lock.
pub const MemoryBackend = struct {
    const Self = @This();

    /// The scheme this backend owns.
    pub const scheme: mod.Scheme = .memory;

    /// Where everything the map keeps is drawn from.
    ///
    /// Process-wide and never torn down: the assets are meant to outlive the nodes
    /// that wrote them, and nothing holds a handle to them. Thread-safe by
    /// construction, which the concurrency contract needs.
    var store_allocator: std.mem.Allocator = std.heap.smp_allocator;

    /// Guards `cache` and every backend's staged session.
    ///
    /// `std.Io.RwLock` rather than `std.Thread.RwLock`: the thread lock hardcodes
    /// OS-thread parking and is not cancellable, so it would fix this as blocking
    /// whatever `Io` a host installed. The `Io` lock defers to the implementation
    /// — on `std.Io.Threaded` a waiter still parks a pool thread, which is what
    /// makes the process-wide serialisation here a real cost rather than a free
    /// one.
    var lock: std.Io.RwLock = .init;

    /// Stored assets, keyed by the owned canonical URL. Shared by every node in
    /// the process, which is what makes an address alone enough to reach one.
    var cache: std.StringHashMapUnmanaged(MemoryEntry) = .empty;

    /// The node's allocator — for results the caller frees, and nothing else.
    allocator: std.mem.Allocator,
    /// Contents being staged by an open session, or null when none is open.
    ///
    /// Drawn from `store_allocator`, not the node's, so committing can hand the
    /// buffer over instead of copying it. Held outside `cache` so nothing a session
    /// writes is visible to a reader until `save` commits it, and under `lock` like
    /// everything else — two concurrent appends into one session would otherwise
    /// race the buffer's length against its capacity and write past the allocation.
    staged: ?std.ArrayList(u8) = null,

    /// Creates a backend over the process-wide store.
    ///
    /// Takes the node's allocator for results the caller frees; everything the map
    /// keeps comes from the static allocator instead, because it outlives the
    /// node.
    ///
    /// - `allocator`: Allocator results handed to the caller are drawn from.
    /// - Returns: The initialised value.
    pub fn init(allocator: std.mem.Allocator) Self {
        return .{ .allocator = allocator };
    }

    /// Discards every stored asset.
    ///
    /// **For tests**, so a suite can start from a known state; nothing in ordinary
    /// use needs it. The assets are shared by every `memory://` node in the process,
    /// so this wipes them out from under any that are live. It reaches the map but
    /// not the sessions staged inside individual backends, so a node holding one
    /// open will revive its key when it commits — call it with no live nodes.
    ///
    /// - `io`: I/O implementation the operation runs under.
    pub fn reset(io: std.Io) void {
        Self.lock.lock(io) catch return;
        defer Self.lock.unlock(io);
        Self.clear();
    }

    /// Discards any staged replacement.
    ///
    /// The stored assets are shared by every `memory://` node in the process and
    /// outlive this backend, so nothing else is released here — dropping a backend
    /// never removes an asset. A staged replacement is discarded rather than
    /// committed, since it was never promised to anyone.
    pub fn deinit(self: *Self) void {
        // Unlocked, unlike `close`: the backend is being destroyed, so anything
        // still holding a reference is a caller error no lock could rescue.
        self.discard();
    }

    /// Begins a replacement of `node`, staged until `save` commits it.
    ///
    /// The staged contents start empty: this is a replacement, not an edit of what
    /// is already there. Nothing is visible to a reader until `save` commits it, and
    /// the previous contents stand until then.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to replace.
    pub fn open(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        if (node.isDirectory()) return mod.StorageError.NotADirectory;

        try Self.lockExclusive(io);
        defer Self.lock.unlock(io);

        if (self.staged != null) {
            log.debug("{s}:{d} :: already open [{s}]", .{ @src().file, @src().line, node.urlString() });
            return mod.StorageError.Permanent;
        }
        self.staged = .empty;
    }

    /// Ends the write session without committing it, leaving the asset untouched.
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
        Self.lockExclusive(io) catch return;
        defer Self.lock.unlock(io);
        self.discard();
    }

    /// Reports whether a replacement is staged and awaiting `save`.
    ///
    /// Advisory: unlocked, and stale the moment it returns even if it were not,
    /// since another operation may commit or discard the session immediately after.
    ///
    /// - Returns: Whether a session is open.
    pub fn isOpen(self: *const Self) bool {
        return self.staged != null;
    }

    /// Reads up to `range` bytes of the stored asset.
    ///
    /// The result is zero-based regardless of `range` and is owned by the caller. A
    /// range running past the end yields what is there rather than failing, and one
    /// starting at or past the end yields no bytes. While a session is open this still
    /// returns the previously committed contents. Fails with `NotFound` when nothing
    /// is stored at the address, and with `NotADirectory` on an address ending in a
    /// separator. Taken under the store's read lock, so it serialises against every
    /// `memory://` write in the process.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to read.
    /// - `range`: The byte range to read; defaults to the whole asset.
    /// - Returns: The bytes read, zero-based and owned by the caller.
    pub fn read(self: *Self, io: std.Io, node: *mod.Node, range: mod.Range) mod.StorageError![]u8 {
        if (node.isDirectory()) return mod.StorageError.NotADirectory;

        try Self.lockShared(io);
        defer Self.lock.unlockShared(io);

        const entry = Self.cache.getPtr(node.urlString()) orelse return mod.StorageError.NotFound;
        const clamped = range.clamp(entry.data.items.len);
        const start: usize = @intCast(clamped.start);
        const count: usize = @intCast(clamped.count);
        return self.allocator.dupe(u8, entry.data.items[start..][0..count]);
    }

    /// Writes up to `range` bytes into `writer`, without materialising a copy.
    ///
    /// Runs under the read lock for the whole transfer, so unlike the disk
    /// backend nothing can change the asset underneath it.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to stream.
    /// - `writer`: Where the bytes are written.
    /// - `range`: The byte range to stream; defaults to the whole asset.
    pub fn streamTo(self: *Self, io: std.Io, node: *mod.Node, writer: *std.Io.Writer, range: mod.Range) mod.StorageError!void {
        // The receiver is the dispatch shape every backend shares, not state this
        // operation needs: the assets it reads are static.
        _ = self;
        if (node.isDirectory()) return mod.StorageError.NotADirectory;

        try Self.lockShared(io);
        defer Self.lock.unlockShared(io);

        const entry = Self.cache.getPtr(node.urlString()) orelse return mod.StorageError.NotFound;
        const clamped = range.clamp(entry.data.items.len);
        const start: usize = @intCast(clamped.start);
        const count: usize = @intCast(clamped.count);
        writer.writeAll(entry.data.items[start..][0..count]) catch |err| {
            log.debug("{s}:{d} :: stream failed [{t}]", .{ @src().file, @src().line, err });
            return mod.StorageError.Permanent;
        };
    }

    /// Overwrites bytes at `offset`, extending the asset if the write runs past it.
    ///
    /// The asset must exist and the offset must be within it: a write never creates,
    /// and one starting past the end fails rather than leaving a hole. Refreshes the
    /// stored size, etag, and modification time, and copies them onto the node — which
    /// `file://` deliberately does not do, so a caller reads attributes through
    /// `fetchAttributes` rather than relying on either. Takes the store's write lock.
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
        const now = Self.nowNanoseconds(io);
        try Self.lockExclusive(io);
        defer Self.lock.unlock(io);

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
            if (end > staged.items.len) try staged.resize(Self.store_allocator, end);
            @memcpy(staged.items[start..end], bytes[0..count]);
            return;
        }

        const entry = Self.cache.getPtr(node.urlString()) orelse return mod.StorageError.NotFound;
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
            try entry.data.resize(Self.store_allocator, end);
        }
        @memcpy(entry.data.items[start..end], bytes[0..count]);
        try Self.refresh(now, node, entry);
    }

    /// Appends to the end of an asset that must already exist.
    ///
    /// Inside a session this is how a body is built without ever holding it whole;
    /// outside one it extends what is stored.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to extend.
    /// - `bytes`: The bytes to append.
    pub fn append(self: *Self, io: std.Io, node: *mod.Node, bytes: []const u8) mod.StorageError!void {
        if (node.isDirectory()) return mod.StorageError.NotADirectory;

        // Read before the lock is taken: the clock is reached through `Io`, and a
        // lock is never held across an `Io` operation.
        const now = Self.nowNanoseconds(io);
        try Self.lockExclusive(io);
        defer Self.lock.unlock(io);

        if (self.staged) |*staged| {
            return staged.appendSlice(Self.store_allocator, bytes);
        }

        const entry = Self.cache.getPtr(node.urlString()) orelse return mod.StorageError.NotFound;
        try entry.data.appendSlice(Self.store_allocator, bytes);
        try Self.refresh(now, node, entry);
    }

    /// Shrinks an asset to at most `length` bytes.
    ///
    /// Truncation is shrink-only: a length at or past the current size is a no-op
    /// rather than a zero-extension. Fails with `NotFound` when nothing is stored at
    /// the address, and with `NotADirectory` on an address ending in a separator.
    /// Takes the store's write lock, so it serialises against every other
    /// `memory://` operation in the process.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to shrink.
    /// - `length`: The size to shrink to.
    pub fn truncate(self: *Self, io: std.Io, node: *mod.Node, length: u64) mod.StorageError!void {
        if (node.isDirectory()) return mod.StorageError.NotADirectory;

        // Read before the lock is taken: the clock is reached through `Io`, and a
        // lock is never held across an `Io` operation.
        const now = Self.nowNanoseconds(io);
        try Self.lockExclusive(io);
        defer Self.lock.unlock(io);

        if (self.staged) |*staged| {
            staged.shrinkRetainingCapacity(mod.Range.cap(length, staged.items.len));
            return;
        }

        const entry = Self.cache.getPtr(node.urlString()) orelse return mod.StorageError.NotFound;
        const target = mod.Range.cap(length, entry.data.items.len);
        entry.data.shrinkRetainingCapacity(target);
        try Self.refresh(now, node, entry);
    }

    /// Commits a staged replacement, or does nothing when none is staged.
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
        const now = Self.nowNanoseconds(io);
        try Self.lockExclusive(io);
        defer Self.lock.unlock(io);

        if (self.staged == null) return;

        var staged = self.staged.?;
        // Cleared up front so every exit below ends the session exactly once.
        self.staged = null;
        errdefer staged.deinit(Self.store_allocator);

        // One swap under the lock, so a reader sees the previous contents or the new
        // ones and never a partial asset. The staged buffer is handed over rather
        // than copied — the session already built the whole body, and copying it
        // would hold two of them at once. An existing entry is refilled rather than
        // re-inserted: `put` would replace the value and strand the old key.
        if (Self.cache.getPtr(node.urlString())) |existing| {
            existing.data.deinit(Self.store_allocator);
            existing.data = staged;
            staged = .empty;
            return Self.refresh(now, node, existing);
        }
        const owned = staged;
        staged = .empty;
        try Self.insert(now, node, owned);
    }

    /// Opens a walk over every asset stored beneath the address.
    ///
    /// Snapshots the matching keys under the lock and walks the copy, so a caller
    /// that abandons the walk cannot stall every other writer in the process.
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
            try Self.lockShared(io);
            defer Self.lock.unlockShared(io);

            var entries = Self.cache.iterator();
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

    /// Copies the stored attributes onto the node.
    ///
    /// Size, type, and timestamps without copying the body. An implicit directory —
    /// one that exists only as a shared prefix of stored keys — has no attributes of
    /// its own, so nothing is written for it. Fails with `NotFound` when nothing is
    /// stored at the address, which keeps absent distinguishable from empty. Any
    /// previously read attribute string on the node is invalidated.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset whose attributes are filled in.
    pub fn fetchAttributes(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        try Self.lockShared(io);
        defer Self.lock.unlockShared(io);

        if (Self.cache.getPtr(node.urlString())) |entry| {
            return Self.populate(node, entry);
        }

        // Only a miss needs the implicit-directory scan, so neither the allocation
        // nor the walk over every entry lands on the hot path.
        const prefix = try self.directoryPrefix(node);
        defer self.allocator.free(prefix);
        if (Self.hasPrefixLocked(prefix)) return;
        return mod.StorageError.NotFound;
    }

    /// Deletes an asset, failing if it is not there.
    ///
    /// The only way the store ever shrinks: it never evicts, so a process that
    /// writes without removing grows to exit.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to delete.
    pub fn remove(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        _ = self;
        if (node.isDirectory()) return mod.StorageError.NotADirectory;

        try Self.lockExclusive(io);
        defer Self.lock.unlock(io);

        const removed = Self.cache.fetchRemove(node.urlString()) orelse return mod.StorageError.NotFound;
        Self.store_allocator.free(removed.key);
        var entry = removed.value;
        entry.deinit(Self.store_allocator);
    }

    /// Moves the asset to `dest`, returning the address it landed at.
    ///
    /// `mv`'s rule, in the terms this backend has. There is no directory object to
    /// stat, so a destination *is* a directory exactly when the keypath beneath it
    /// is populated — and then the source nests inside it under its own name.
    /// Anything else is a rename onto the destination itself.
    ///
    /// **The path components are a keypath.** The store is one flat map, but an
    /// address names a hierarchy, and a move only lands where that hierarchy already
    /// reaches: a destination whose parent keypath holds nothing is `NotFound`, as
    /// it would be on disk. This is the one place `move` is stricter than
    /// `open`/`append`/`save`, which still create at a fresh keypath.
    ///
    /// Atomic, including for a directory: the whole prefix rewrite happens under one
    /// hold of the write lock, so no reader sees a tree half under each address. The
    /// price is that every `memory://` operation in the process waits for it, for
    /// time proportional to the number of keys beneath the prefix — the same bargain
    /// the lock already makes, over a longer operation than usual.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset or directory to move.
    /// - `dest`: Where to move it; a populated keypath takes it inside.
    /// - Returns: The canonical address the asset landed at, owned by the caller.
    pub fn move(self: *Self, io: std.Io, node: *mod.Node, dest: *mod.Node) mod.StorageError![]u8 {
        if (dest.scheme() != .memory) return mod.StorageError.InvalidUrl;

        // Read before the lock. The clock dispatches through the `Io` vtable like
        // every other operation, and nothing here may hold the lock across one.
        const now = Self.nowNanoseconds(io);

        const dest_prefix = try self.directoryPrefix(dest);
        defer self.allocator.free(dest_prefix);

        try Self.lockExclusive(io);
        defer Self.lock.unlock(io);

        const nests = Self.hasPrefixLocked(dest_prefix);

        // An address can name a directory without the trailing slash that marks one,
        // and `exists` already answers for that shape by scanning the keypath — so a
        // move has to as well, or the two disagree about what the same address names.
        // Ordered so the scan only follows a miss: an asset stored at the exact key
        // wins, which is a state a filesystem could not have produced but this store
        // can.
        const source_is_directory = node.isDirectory() or blk: {
            if (Self.cache.contains(node.urlString())) break :blk false;
            const prefix = try self.directoryPrefix(node);
            defer self.allocator.free(prefix);
            break :blk Self.hasPrefixLocked(prefix);
        };

        const name = std.Io.Dir.path.basenamePosix(node.path());

        const target_url = if (nests)
            try mod.NodeUrl.childUrl(self.allocator, dest.urlString(), name, source_is_directory)
        else
            self.allocator.dupe(u8, dest.urlString()) catch return mod.StorageError.OutOfMemory;
        errdefer self.allocator.free(target_url);

        const target_path = if (nests)
            try self.childPath(dest.path(), name, source_is_directory)
        else
            self.allocator.dupe(u8, dest.path()) catch return mod.StorageError.OutOfMemory;
        defer self.allocator.free(target_path);

        // Moving onto the asset it already names does nothing, which is what
        // `rename(2)` answers — and what stops a replace-then-delete deleting
        // exactly what it just wrote.
        if (std.mem.eql(u8, target_url, node.urlString())) return target_url;

        // A destination spelled as a directory that does not exist is `mv f.txt d/`
        // with `d` absent, which is an error there and a `rename(2)` failure on disk.
        // Without this the store would take the asset under a key that *is* a
        // directory address — `isDirectory` true, so every byte operation on it
        // refused — leaving it written and unreachable. A directory source is the
        // other half of `mv`'s rule and renames onto that name instead.
        if (dest.isDirectory() and !nests and !source_is_directory) {
            log.debug("{s}:{d} :: destination directory absent [{s}]", .{
                @src().file, @src().line, dest.urlString(),
            });
            return mod.StorageError.NotFound;
        }

        try Self.requireParentLocked(target_path);

        if (source_is_directory) {
            try self.moveTreeLocked(now, node, target_url, target_path);
        } else {
            try Self.moveEntryLocked(now, node.urlString(), target_url, target_path);
        }
        return target_url;
    }

    /// Reports whether an asset or an implicit-prefix directory exists at the address.
    ///
    /// Directories are prefixes rather than entries here, so one exists exactly
    /// when something is stored beneath it — which is why the scan is needed at
    /// all.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset or directory to test for.
    /// - Returns: Whether anything exists at the address.
    pub fn exists(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!bool {
        try Self.lockShared(io);
        defer Self.lock.unlockShared(io);

        if (Self.cache.contains(node.urlString())) return true;

        // Only a miss needs the implicit-directory scan, so neither the allocation
        // nor the walk over every entry lands on the hot path.
        const prefix = try self.directoryPrefix(node);
        defer self.allocator.free(prefix);
        return Self.hasPrefixLocked(prefix);
    }

    /// Checks that a directory could stand at the address, storing nothing.
    ///
    /// Directories are implicit prefixes here, so an empty one cannot exist and there
    /// is nothing to create: the directory becomes observable — to `exists`, `list`
    /// and a nesting `move` — once something is stored beneath it, which a session
    /// already does at any keypath. What *can* be wrong is an asset in the way, at
    /// the address or at one of its parents, which is `NotADirectory` as it would be
    /// on disk. The mode is accepted and ignored, since this store keeps none.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory to create.
    /// - `mode`: Accepted for the shared shape, and ignored.
    pub fn createDirectory(self: *Self, io: std.Io, node: *mod.Node, mode: ?u32) mod.StorageError!void {
        _ = self;
        _ = mode;
        const leaf = std.mem.trimEnd(u8, node.path(), "/");

        try Self.lockShared(io);
        defer Self.lock.unlockShared(io);

        var entries = Self.cache.valueIterator();
        while (entries.next()) |entry| {
            // An asset whose path is the leaf, or a whole-component prefix of it,
            // stands where a directory in the chain would have to be.
            if (!std.mem.startsWith(u8, leaf, entry.path)) continue;
            if (leaf.len == entry.path.len or leaf[entry.path.len] == '/') {
                log.debug("{s}:{d} :: an asset occupies the directory chain [{s}] [{s}]", .{
                    @src().file, @src().line, node.urlString(), entry.path,
                });
                return mod.StorageError.NotADirectory;
            }
        }
    }

    /// Accepts a mode for an asset or directory that exists, storing nothing.
    ///
    /// This store keeps no permissions, so the only answer with content is whether
    /// anything is there: `NotFound` when it is not, on the same terms as `exists`.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset or directory whose mode is set.
    /// - `mode`: Accepted for the shared shape, and ignored.
    pub fn setPermissions(self: *Self, io: std.Io, node: *mod.Node, mode: u32) mod.StorageError!void {
        _ = mode;
        if (!try self.exists(io, node)) return mod.StorageError.NotFound;
    }

    /// Removes every asset stored beneath the keypath the address names.
    ///
    /// A directory here is its prefix, so removing the tree is removing every key
    /// beneath it — collected first and then dropped in one hold of the write lock, so
    /// no reader sees a tree half gone. Fails with `NotADirectory` when an asset is
    /// stored at the address itself (the exact key wins, as in `list`), with
    /// `NotFound` when nothing is stored beneath, and with `InvalidUrl` on the root
    /// keypath, which would empty the whole process-wide store. A session staged on
    /// some node beneath the prefix is not reached, and revives its key on commit.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory to remove.
    pub fn removeTree(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        const leaf = std.mem.trimEnd(u8, node.path(), "/");
        if (leaf.len == 0) {
            log.debug("{s}:{d} :: refusing to empty the whole store [{s}]", .{ @src().file, @src().line, node.urlString() });
            return mod.StorageError.InvalidUrl;
        }
        const prefix = try self.allocator.print("{s}/", .{leaf});
        defer self.allocator.free(prefix);

        var doomed: std.ArrayList([]const u8) = .empty;
        defer doomed.deinit(self.allocator);

        try Self.lockExclusive(io);
        defer Self.lock.unlock(io);

        // Collected before anything is removed: the map cannot shrink while it is
        // being walked, and every fallible step has to precede the first removal.
        var entries = Self.cache.iterator();
        while (entries.next()) |entry| {
            if (std.mem.eql(u8, entry.value_ptr.path, leaf)) return mod.StorageError.NotADirectory;
            if (!std.mem.startsWith(u8, entry.value_ptr.path, prefix)) continue;
            try doomed.append(self.allocator, entry.key_ptr.*);
        }
        if (doomed.items.len == 0) return mod.StorageError.NotFound;

        // Nothing below can fail.
        for (doomed.items) |key| {
            const removed = Self.cache.fetchRemove(key).?;
            Self.store_allocator.free(removed.key);
            var entry = removed.value;
            entry.deinit(Self.store_allocator);
        }
    }

    /// Refuses a raw file handle: memory:// has no file behind an address.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address asked about.
    /// - `options`: The mode asked for.
    /// - Returns: `Unsupported`, always.
    pub fn openFile(self: *Self, io: std.Io, node: *mod.Node, options: mod.OpenFileOptions) mod.StorageError!std.Io.File {
        _ = .{ self, io, options };
        log.debug("{s}:{d} :: memory has no file to open [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Refuses link resolution: memory:// has no symbolic links.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address asked about.
    /// - Returns: `Unsupported`, always.
    pub fn resolveLinks(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError![]u8 {
        _ = .{ self, io };
        log.debug("{s}:{d} :: memory has no links to resolve [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Snapshots the immediate children of the keypath the address names.
    ///
    /// A child directory is inferred from a stored path that runs on past the next
    /// separator, and is yielded once however much lies beneath it. Taken under the
    /// shared lock and released before the first `next`, like `enumerate`. Fails
    /// with `NotADirectory` when an asset is stored at the address itself — the exact
    /// key wins, as in `move` — and with `NotFound` when nothing is stored beneath it,
    /// which is the only way a directory can be absent here.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory whose children are listed.
    /// - Returns: An open listing; the caller must close it.
    pub fn list(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!mod.NodeIterator {
        // Built here rather than by `directoryPrefix`, because the root keypath has
        // to match every stored path rather than none of them.
        const leaf = std.mem.trimEnd(u8, node.path(), "/");
        const prefix = if (leaf.len == 0)
            try self.allocator.dupe(u8, "")
        else
            try self.allocator.print("{s}/", .{leaf});
        defer self.allocator.free(prefix);

        // Keyed by the child's URL so a directory with many entries beneath it is
        // yielded once; the map owns nothing, the list below owns every URL.
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(self.allocator);
        var urls: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (urls.items) |url| self.allocator.free(url);
            urls.deinit(self.allocator);
        }

        {
            try Self.lockShared(io);
            defer Self.lock.unlockShared(io);

            var entries = Self.cache.valueIterator();
            while (entries.next()) |entry| {
                if (std.mem.eql(u8, entry.path, leaf)) return mod.StorageError.NotADirectory;
                if (!std.mem.startsWith(u8, entry.path, prefix)) continue;

                const rest = entry.path[prefix.len..];
                const cut = std.mem.findScalar(u8, rest, '/');
                const name = rest[0 .. cut orelse rest.len];
                if (name.len == 0) continue;
                const url = try mod.NodeUrl.childUrl(self.allocator, node.urlString(), name, cut != null);
                const slot = seen.getOrPut(self.allocator, url) catch |err| {
                    self.allocator.free(url);
                    return err;
                };
                if (slot.found_existing) {
                    self.allocator.free(url);
                    continue;
                }
                urls.append(self.allocator, url) catch |err| {
                    _ = seen.remove(url);
                    self.allocator.free(url);
                    return err;
                };
            }
        }

        if (urls.items.len == 0) return mod.StorageError.NotFound;
        return .{ .snapshot = .{
            .allocator = self.allocator,
            .urls = try urls.toOwnedSlice(self.allocator),
        } };
    }

    /// Releases every stored asset.
    ///
    /// Frees both the keys and the entries behind them, so every slice any node read
    /// out of the store is invalidated. Must be called with the write lock held, or
    /// from a teardown where there is nothing left to contend with.
    fn clear() void {
        var entries = Self.cache.iterator();
        while (entries.next()) |entry| {
            Self.store_allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(Self.store_allocator);
        }
        Self.cache.clearAndFree(Self.store_allocator);
    }

    /// Ends any open session, discarding whatever it staged.
    ///
    /// The stored asset is left exactly as it was — nothing here can publish a staged
    /// replacement. Does nothing when no session is open. Must be called with the
    /// write lock held, or from `deinit` where there is nothing left to contend with.
    fn discard(self: *Self) void {
        if (self.staged) |*staged| staged.deinit(Self.store_allocator);
        self.staged = null;
    }

    /// Takes the write lock, mapping cancellation onto the storage error set.
    ///
    /// Cancellation is not a storage failure, but every caller in this file
    /// reports the library's error set, so it is translated once here.
    ///
    /// - `io`: I/O implementation the operation runs under.
    fn lockExclusive(io: std.Io) mod.StorageError!void {
        Self.lock.lock(io) catch return mod.StorageError.Cancelled;
    }

    /// Takes the read lock, mapping cancellation onto the storage error set.
    ///
    /// The shared counterpart to `lockExclusive`, so concurrent readers never
    /// serialise against each other.
    ///
    /// - `io`: I/O implementation the operation runs under.
    fn lockShared(io: std.Io) mod.StorageError!void {
        Self.lock.lockShared(io) catch return mod.StorageError.Cancelled;
    }

    /// Stores a new entry, taking ownership of `data`.
    ///
    /// Ownership transfers only if this succeeds; on any failure `data` is released
    /// here and nothing reaches the store.
    ///
    /// - `now`: Wall-clock nanoseconds; stamps the entry and becomes its etag.
    /// - `node`: The asset being stored, whose attributes are filled in.
    /// - `data`: The contents to take ownership of.
    fn insert(now: i96, node: *mod.Node, data: std.ArrayList(u8)) mod.StorageError!void {
        var owned = data;
        errdefer owned.deinit(Self.store_allocator);

        const key = try Self.store_allocator.dupe(u8, node.urlString());
        errdefer Self.store_allocator.free(key);

        const path = try Self.store_allocator.dupe(u8, node.path());
        errdefer Self.store_allocator.free(path);

        const content_type = try Self.store_allocator.dupe(u8, node.effectiveContentType());
        errdefer Self.store_allocator.free(content_type);

        const etag = try Self.store_allocator.print("{d}", .{now});
        errdefer Self.store_allocator.free(etag);

        const entry: MemoryEntry = .{
            .data = owned,
            .path = path,
            .content_type = content_type,
            .etag = etag,
            .created = Self.toSeconds(now),
            .modified = Self.toSeconds(now),
        };

        // Filled from the entry before it is stored, so that the insert is the last
        // step that can fail. Populating afterwards would leave a failure unable to
        // unwind: the errdefers above would release memory the store now points at.
        try Self.populate(node, &entry);
        try Self.cache.put(Self.store_allocator, key, entry);
    }

    /// Refreshes an entry's attributes after a mutation and copies them onto the node.
    ///
    /// Restamps size, etag, and modification time, so the etag changes on every
    /// mutation and a caller watching one entry can tell it moved. Must be called with
    /// the write lock held.
    ///
    /// Takes the time rather than reading it, because the caller holds the lock and
    /// the clock is reached through `Io`.
    ///
    /// - `now`: Wall-clock nanoseconds; stamps the entry and becomes its etag.
    /// - `node`: The asset whose attributes are refreshed.
    /// - `entry`: The stored entry to copy from.
    fn refresh(now: i96, node: *mod.Node, entry: *MemoryEntry) mod.StorageError!void {
        const etag = try Self.store_allocator.print("{d}", .{now});
        Self.store_allocator.free(entry.etag);
        entry.etag = etag;
        entry.modified = Self.toSeconds(now);
        try Self.populate(node, entry);
    }

    /// Copies an entry's attributes onto the node, honouring the in-place contract.
    ///
    /// This backend fills attributes on every mutation, unlike the disk one, since
    /// the bytes and their metadata are already in hand under the lock.
    ///
    /// - `node`: The asset the attributes are copied onto.
    /// - `entry`: The stored entry to copy from.
    fn populate(node: *mod.Node, entry: *const MemoryEntry) mod.StorageError!void {
        node.size = entry.data.items.len;
        node.created = entry.created;
        node.modified = entry.modified;
        try node.setContentType(entry.content_type);
        try node.setEtag(entry.etag);
    }

    /// Builds the path prefix matching everything stored under the address.
    ///
    /// Ends in a separator, which is what keeps a sibling merely sharing a name —
    /// `pre.bin` alongside `pre/` — from matching. Directories are implicit here, so
    /// this prefix is the only thing that makes one addressable at all.
    ///
    /// - `node`: The directory address.
    /// - Returns: The prefix, owned by the caller.
    fn directoryPrefix(self: *Self, node: *mod.Node) mod.StorageError![]const u8 {
        const path = node.path();
        if (std.mem.endsWith(u8, path, "/")) return self.allocator.dupe(u8, path);
        return self.allocator.print("{s}/", .{path});
    }

    /// Reports whether any stored asset lies under `prefix`.
    ///
    /// Must be called with a lock held.
    ///
    /// A scan, so it is reached only after a point lookup misses — an implicit
    /// directory is the uncommon answer, and it must not cost the common one.
    ///
    /// - `prefix`: The path prefix to match.
    /// - Returns: Whether any stored asset lies under the prefix.
    fn hasPrefixLocked(prefix: []const u8) bool {
        var entries = Self.cache.valueIterator();
        while (entries.next()) |entry| {
            if (std.mem.startsWith(u8, entry.path, prefix)) return true;
        }
        return false;
    }

    /// Builds the decoded path of `name` inside the directory path `base`.
    ///
    /// The path counterpart of `NodeUrl.childUrl`: an entry keeps its decoded path
    /// alongside its key so enumeration can prefix-match without reparsing, so a
    /// move has to produce both spellings of where it landed.
    ///
    /// - `base`: The directory's decoded path, with or without its trailing slash.
    /// - `name`: The child's decoded name.
    /// - `is_directory`: Whether the child is itself a directory, which decides the
    ///   trailing slash that makes one addressable.
    /// - Returns: The child's decoded path, owned by the caller.
    fn childPath(
        self: *Self,
        base: []const u8,
        name: []const u8,
        is_directory: bool,
    ) mod.StorageError![]const u8 {
        const trimmed = std.mem.trimEnd(u8, base, "/");
        const tail: []const u8 = if (is_directory) "/" else "";
        if (trimmed.len == 0) {
            return self.allocator.print("{s}{s}", .{ name, tail });
        }
        return self.allocator.print("{s}/{s}{s}", .{ trimmed, name, tail });
    }

    /// Fails unless the keypath above `path` is populated.
    ///
    /// A path component names a level of a hierarchy even though the store is flat,
    /// and a move lands only where that hierarchy already reaches — the same rule
    /// `mv` applies, expressed with the only evidence this backend has for a
    /// directory existing. A target at the root has no parent to require. Must be
    /// called with the lock held.
    ///
    /// - `path`: The decoded path the move would land at.
    fn requireParentLocked(path: []const u8) mod.StorageError!void {
        const trimmed = std.mem.trimEnd(u8, path, "/");
        const cut = std.mem.findScalarLast(u8, trimmed, '/') orelse return;
        const parent = trimmed[0 .. cut + 1];
        if (!Self.hasPrefixLocked(parent)) {
            log.debug("{s}:{d} :: destination keypath absent [{s}]", .{ @src().file, @src().line, parent });
            return mod.StorageError.NotFound;
        }
    }

    /// Re-keys one stored asset, restamping it as the mutation it is.
    ///
    /// Every fallible step runs before the map is touched, so the sequence that
    /// actually moves the entry cannot fail part-way and lose it — the same ordering
    /// rule `insert` follows, for the same reason. Must be called with the write
    /// lock held.
    ///
    /// - `now`: Wall-clock nanoseconds; restamps the entry and becomes its etag.
    /// - `source_key`: The key the asset is stored under.
    /// - `target_key`: The key it moves to.
    /// - `target_path`: The decoded path behind `target_key`.
    fn moveEntryLocked(
        now: i96,
        source_key: []const u8,
        target_key: []const u8,
        target_path: []const u8,
    ) mod.StorageError!void {
        if (!Self.cache.contains(source_key)) return mod.StorageError.NotFound;

        const path = try Self.store_allocator.dupe(u8, target_path);
        errdefer Self.store_allocator.free(path);
        const etag = try Self.store_allocator.print("{d}", .{now});
        errdefer Self.store_allocator.free(etag);
        const key = try Self.store_allocator.dupe(u8, target_key);
        errdefer Self.store_allocator.free(key);
        try Self.cache.ensureUnusedCapacity(Self.store_allocator, 1);

        // Nothing below can fail.
        const removed = Self.cache.fetchRemove(source_key).?;
        Self.store_allocator.free(removed.key);
        var entry = removed.value;
        Self.store_allocator.free(entry.path);
        Self.store_allocator.free(entry.etag);
        entry.path = path;
        entry.etag = etag;
        entry.modified = Self.toSeconds(now);

        // A rename replaces whatever was there, so the previous occupant goes.
        if (Self.cache.fetchRemove(target_key)) |previous| {
            Self.store_allocator.free(previous.key);
            var displaced = previous.value;
            displaced.deinit(Self.store_allocator);
        }
        Self.cache.putAssumeCapacity(key, entry);
    }

    /// Re-keys every asset beneath a prefix, as one indivisible step.
    ///
    /// The whole rewrite is prepared before anything is applied, so a failure part
    /// of the way through cannot leave a tree split across two addresses. Must be
    /// called with the write lock held.
    ///
    /// - `now`: Wall-clock nanoseconds; restamps each entry and becomes its etag.
    /// - `node`: The directory being moved.
    /// - `target_url`: The address the directory lands at.
    /// - `target_path`: The decoded path behind `target_url`.
    fn moveTreeLocked(
        self: *Self,
        now: i96,
        node: *mod.Node,
        target_url: []const u8,
        target_path: []const u8,
    ) mod.StorageError!void {
        const source_prefix = try self.directoryPrefix(node);
        defer self.allocator.free(source_prefix);

        const target_prefix = if (std.mem.endsWith(u8, target_path, "/"))
            try self.allocator.dupe(u8, target_path)
        else
            try self.allocator.print("{s}/", .{target_path});
        defer self.allocator.free(target_prefix);

        // Replacing a populated directory is `DirNotEmpty` on a real filesystem,
        // and `DirectoryNotEmpty` has sat in the error set for exactly this since
        // before any operation raised it.
        if (Self.hasPrefixLocked(target_prefix)) return mod.StorageError.DirectoryNotEmpty;

        var moved: std.ArrayList(MovedKey) = .empty;
        defer moved.deinit(self.allocator);
        errdefer for (moved.items) |item| {
            Self.store_allocator.free(item.to);
            Self.store_allocator.free(item.path);
            Self.store_allocator.free(item.etag);
        };

        // Collected before anything is mutated: the map cannot be rewritten while
        // it is being walked.
        var entries = Self.cache.iterator();
        while (entries.next()) |item| {
            const path = item.value_ptr.path;
            if (!std.mem.startsWith(u8, path, source_prefix)) continue;
            const suffix = path[source_prefix.len..];

            const to = try mod.NodeUrl.childUrl(Self.store_allocator, target_url, suffix, false);
            errdefer Self.store_allocator.free(to);
            const rebased = try Self.store_allocator.print("{s}{s}", .{ target_prefix, suffix });
            errdefer Self.store_allocator.free(rebased);
            const etag = try Self.store_allocator.print("{d}", .{now});
            errdefer Self.store_allocator.free(etag);
            try moved.append(self.allocator, .{
                .from = item.key_ptr.*,
                .to = to,
                .path = rebased,
                .etag = etag,
            });
        }

        if (moved.items.len == 0) return mod.StorageError.NotFound;
        try Self.cache.ensureUnusedCapacity(Self.store_allocator, @intCast(moved.items.len));

        // Nothing below can fail, which is what makes the rewrite indivisible.
        const stamp = Self.toSeconds(now);
        for (moved.items) |item| {
            const removed = Self.cache.fetchRemove(item.from).?;
            Self.store_allocator.free(removed.key);
            var entry = removed.value;
            Self.store_allocator.free(entry.path);
            Self.store_allocator.free(entry.etag);
            entry.path = item.path;
            entry.etag = item.etag;
            entry.modified = stamp;
            Self.cache.putAssumeCapacity(item.to, entry);
        }
    }

    /// Reads the current wall-clock time, unrounded.
    ///
    /// Nanoseconds rather than seconds because the etag is the timestamp: a
    /// second-granular value would repeat across every mutation in the same
    /// second, and change detection would go quiet exactly when it mattered.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - Returns: The time in nanoseconds since the Unix epoch.
    fn nowNanoseconds(io: std.Io) i96 {
        return std.Io.Clock.real.now(io).nanoseconds;
    }

    /// Converts a nanosecond timestamp into the Unix seconds attributes carry.
    ///
    /// The clock is read at full precision because the etag needs it; attributes
    /// carry seconds, so the truncation happens here rather than at the read.
    ///
    /// - `nanoseconds`: The time to convert.
    /// - Returns: The time in Unix seconds.
    fn toSeconds(nanoseconds: i96) i64 {
        return @intCast(@divTrunc(nanoseconds, std.time.ns_per_s));
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "memory backend passes the conformance suite" {
    const allocator = std.testing.allocator;
    var backend = mod.MemoryBackend.init(allocator);
    defer backend.deinit();

    try mod.Conformance.runAll(mod.MemoryBackend, &backend, allocator, std.testing.io, "memory://");
    try mod.Conformance.runFileUnsupported(mod.MemoryBackend, &backend, allocator, std.testing.io, "memory://");
}

test "memory backend populates node attributes on every write" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var backend = mod.MemoryBackend.init(allocator);
    defer backend.deinit();

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///backend/attrs.json");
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

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///backend/stable.bin");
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

    var node = try mod.Node.init(allocator, io, .{ .block = .empty }, "memory:///backend/contended.bin");
    defer node.deinit();

    try node.open();

    // One competitor in the contended-session case. A named type rather than a
    // closure because a task's entry point has to be a function the spawn can
    // name. A plain comment, not a doc comment: Zig has no doc comments on locals.
    const Worker = struct {
        /// Hammers one session from a task of its own.
        ///
        /// Appends are swallowed rather than reported: the point is that concurrent
        /// appends cannot corrupt the staged buffer, not that any particular one
        /// succeeds — which of them wins is undefined by the contract.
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
        const url = try std.fmt.bufPrint(&buffer, "memory:///backend/bulk/{d}.bin", .{index});
        var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, url);
        defer node.deinit();
        try backend.open(io, &node);
        try backend.append(io, &node, "x");
        try backend.save(io, &node);
    }

    var root = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///backend/bulk/");
    defer root.deinit();
    var iterator = try backend.enumerate(io, &root);
    defer iterator.close();

    var seen: usize = 0;
    while (try iterator.next()) |_| seen += 1;
    try std.testing.expectEqual(64, seen);
}

test "memory backend etags survive a reset" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var backend = mod.MemoryBackend.init(allocator);
    defer backend.deinit();

    var node = try mod.Node.init(allocator, io, .{ .block = .empty }, "memory:///backend/etag.bin");
    defer node.deinit();

    // Reset *first*, so what follows is whatever an emptied store issues. The
    // assets are process-wide, so without this the first etag carries whatever
    // other tests had already advanced — and a counter that reset returns to zero
    // would be compared against that instead of against its own reissued value,
    // which is exactly the bug this case exists to catch.
    mod.MemoryBackend.reset(io);
    try backend.open(io, &node);
    try backend.append(io, &node, "first");
    try backend.save(io, &node);
    const before = try allocator.dupe(u8, node.etag.?);
    defer allocator.free(before);

    mod.MemoryBackend.reset(io);
    try backend.open(io, &node);
    try backend.append(io, &node, "second");
    try backend.save(io, &node);

    // The etag is a wall-clock reading rather than a counter, so emptying the
    // store cannot hand back a value a caller has already seen.
    try std.testing.expect(!std.mem.eql(u8, before, node.etag.?));
}

test "memory backend models a directory as the prefix beneath it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var backend = mod.MemoryBackend.init(allocator);
    defer backend.deinit();

    var directory = try mod.Node.init(allocator, io, .{ .block = .empty }, "memory:///backend/modelled/");
    defer directory.deinit();

    // Nothing is stored for a directory, so creating one leaves nothing to find
    // until something lands beneath it — the documented edge of this model.
    try backend.createDirectory(io, &directory, 0o700);
    try std.testing.expect(!try backend.exists(io, &directory));
    try std.testing.expectError(mod.StorageError.NotFound, backend.list(io, &directory));
    try std.testing.expectError(mod.StorageError.NotFound, backend.setPermissions(io, &directory, 0o700));

    for ([_][]const u8{ "a.bin", "sub/b.bin", "sub/c.bin" }) |name| {
        // SAFETY: `bufPrint` writes the URL before anything reads it, and only the
        // slice it returns is used.
        var buffer: [96]u8 = undefined;
        const url = try std.fmt.bufPrint(&buffer, "memory:///backend/modelled/{s}", .{name});
        var asset = try mod.Node.init(allocator, io, .{ .block = .empty }, url);
        defer asset.deinit();
        try backend.open(io, &asset);
        try backend.save(io, &asset);
    }

    // Two assets beneath `sub/` still make one child directory.
    var listing = try backend.list(io, &directory);
    defer listing.close();
    var seen: usize = 0;
    while (try listing.next()) |url| {
        try std.testing.expect(std.mem.eql(u8, url, "memory://localhost/backend/modelled/a.bin") or
            std.mem.eql(u8, url, "memory://localhost/backend/modelled/sub/"));
        seen += 1;
    }
    try std.testing.expectEqual(2, seen);
    try backend.setPermissions(io, &directory, 0o700);
}

test "memory backend refuses to empty the whole store" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var backend = mod.MemoryBackend.init(allocator);
    defer backend.deinit();

    var keeper = try mod.Node.init(allocator, io, .{ .block = .empty }, "memory:///backend/rmtree-keeper.bin");
    defer keeper.deinit();
    try backend.open(io, &keeper);
    try backend.save(io, &keeper);

    var root = try mod.Node.init(allocator, io, .{ .block = .empty }, "memory:///");
    defer root.deinit();
    try std.testing.expectError(mod.StorageError.InvalidUrl, backend.removeTree(io, &root));
    try std.testing.expect(try backend.exists(io, &keeper));
}
