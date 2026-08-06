const std = @import("std");
const log = std.log.scoped(.zigstorage_file_backend);
const mod = @import("module.zig");

/// The `file://` backend: the real filesystem, addressed directly.
///
/// A `file://` node's URL *is* a real path — there is no configured root and no
/// sandbox, so a node can touch anything the process can. That is the deliberate
/// consequence of "the URL is the resource", carried over from the Swift package.
///
/// Reads are positional, so a small slice of a huge file never loads the whole
/// thing. `create` is atomic through a temp-file-and-rename; the in-place
/// mutations (`write`, `append`, `truncate`) are not, exactly as on the Swift
/// side, and concurrent writers to one path are arbitrated by the filesystem
/// rather than by this backend.
///
/// Atomicity is not durability, and the mutating operations take `fsync` to ask
/// for both. Two boundaries bound what `fsync` buys:
///
/// Only the file is synced, never its parent directory. A crash immediately after
/// the rename can therefore leave the destination holding its *previous*
/// contents — a lost update, never a torn or zero-filled asset. Closing that
/// window needs a directory `fsync`, which `std.Io.Dir` does not expose and which
/// has no portable spelling on Windows.
///
/// `remove` takes no `fsync` and cannot: a durable unlink is exactly the directory
/// sync ruled out above, so deletion stays best-effort by construction.
///
/// Unlike memory, a write does **not** populate the node's attributes: that would
/// cost an extra stat per write, and a post-write stat failure would spuriously
/// fail a durable write. Disk attributes come only from `fetchAttributes`.
pub const FileBackend = struct {
    const Self = @This();

    /// The scheme this backend owns.
    pub const scheme: mod.Scheme = .file;

    /// Chunk size for streaming reads, so a large asset never lands in memory
    /// whole.
    const stream_chunk: usize = 64 * 1024;

    allocator: std.mem.Allocator,
    /// Distinguishes concurrent temp files during atomic creates.
    sequence: std.atomic.Value(u64) = .init(0),

    /// Create a backend over the real filesystem.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - Returns: The initialised value.
    pub fn init(allocator: std.mem.Allocator) Self {
        return .{ .allocator = allocator };
    }

    /// Release the backend. It owns nothing.
    pub fn deinit(self: *Self) void {
        _ = self;
    }

    /// Read up to `range` bytes. The result is owned by the caller.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to read.
    /// - `range`: The byte range to read; defaults to the whole asset.
    /// - Returns: The bytes read, zero-based and owned by the caller.
    pub fn read(self: *Self, io: std.Io, node: *mod.Node, range: mod.Range) mod.StorageError![]u8 {
        const path = try self.absolutePath(node);
        defer self.allocator.free(path);

        var file = try self.openRead(io, node, path);
        defer file.close(io);

        const stat = file.stat(io) catch |err| return Self.mapError(err);
        const clamped = range.clamp(stat.size);
        const count: usize = @intCast(clamped.count);

        const bytes = try self.allocator.alloc(u8, count);
        errdefer self.allocator.free(bytes);
        if (count == 0) return bytes;

        const read_count = file.readPositionalAll(io, bytes, clamped.start) catch |err| {
            return Self.mapError(err);
        };
        // A short read means the file shrank under us; hand back what is real.
        if (read_count == bytes.len) return bytes;
        return self.allocator.realloc(bytes, read_count) catch bytes[0..read_count];
    }

    /// Write up to `range` bytes into `writer`, without holding the asset in memory.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to stream.
    /// - `writer`: Where the bytes are written.
    /// - `range`: The byte range to stream; defaults to the whole asset.
    pub fn streamTo(self: *Self, io: std.Io, node: *mod.Node, writer: *std.Io.Writer, range: mod.Range) mod.StorageError!void {
        const path = try self.absolutePath(node);
        defer self.allocator.free(path);

        var file = try self.openRead(io, node, path);
        defer file.close(io);

        const stat = file.stat(io) catch |err| return Self.mapError(err);
        const clamped = range.clamp(stat.size);

        var buffer: [Self.stream_chunk]u8 = undefined;
        var offset = clamped.start;
        var remaining = clamped.count;
        while (remaining > 0) {
            const want: usize = @intCast(@min(remaining, buffer.len));
            const got = file.readPositionalAll(io, buffer[0..want], offset) catch |err| {
                return Self.mapError(err);
            };
            if (got == 0) break;
            writer.writeAll(buffer[0..got]) catch |err| {
                log.debug("{s}:{d} :: stream failed [{t}]", .{ @src().file, @src().line, err });
                return mod.StorageError.Permanent;
            };
            offset += got;
            remaining -= got;
        }
    }

    /// Write the asset whole, replacing whatever was there. Either the new
    /// contents land or the previous ones survive — never a partial asset.
    ///
    /// Existing contents are always overwritten. A caller that must not clobber
    /// an asset checks `exists` first; guarding it here would have been a race
    /// anyway, since another writer can win between the check and the rename.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to write.
    /// - `bytes`: The contents to store.
    /// - `fsync`: Whether the contents must reach the storage medium before this
    ///   reports success. A failed sync fails the whole operation with
    ///   `NotDurable`, leaving the destination untouched.
    pub fn create(self: *Self, io: std.Io, node: *mod.Node, bytes: []const u8, fsync: bool) mod.StorageError!void {
        // `std.Io.Dir.createFileAtomic` exists but is not usable here: it opens an
        // unnamed ephemeral file, which several filesystems refuse, and it offers
        // no sync point between the write and the rename. The temp-then-rename
        // sequence is hand-rolled so that point exists — the JSON format layer's
        // read-merge-write depends on a create either fully landing or not landing
        // at all.
        if (node.isDirectory()) return mod.StorageError.NotADirectory;

        const path = try self.absolutePath(node);
        defer self.allocator.free(path);

        try self.ensureParent(io, path);

        const temp = try self.temporaryPath(path);
        defer self.allocator.free(temp);

        {
            var file = std.Io.Dir.createFileAbsolute(io, temp, .{}) catch |err| {
                return Self.mapError(err);
            };
            // Registered before the write, not after the block: a failure inside it
            // would otherwise leave the temp file behind.
            errdefer std.Io.Dir.deleteFileAbsolute(io, temp) catch |err| {
                log.warn("{s}:{d} :: leaked temp file [{s}] [{t}]", .{ @src().file, @src().line, temp, err });
            };
            defer file.close(io);

            file.writePositionalAll(io, bytes, 0) catch |err| {
                return Self.mapError(err);
            };
            // Before the rename, so the commit point is never reached with the
            // contents still only in the page cache.
            if (fsync) try Self.syncFile(io, file);
        }
        errdefer std.Io.Dir.deleteFileAbsolute(io, temp) catch |err| {
            log.warn("{s}:{d} :: leaked temp file [{s}] [{t}]", .{ @src().file, @src().line, temp, err });
        };

        // The rename is the commit point. POSIX replaces atomically; Windows
        // needs the destination gone first, so a replace there is not atomic —
        // a documented platform divergence rather than a silent one.
        if (mod.is_windows) {
            // Absence is the normal case here; anything else surfaces on the
            // rename below, which is the real commit point.
            std.Io.Dir.deleteFileAbsolute(io, path) catch |err| {
                log.debug("{s}:{d} :: pre-rename unlink [{t}]", .{ @src().file, @src().line, err });
            };
        }
        std.Io.Dir.renameAbsolute(temp, path, io) catch |err| return Self.mapError(err);
    }

    /// Write the asset whole from a stream, atomically, replacing whatever was
    /// there. The body is never held in memory, so an asset larger than RAM can
    /// still be stored.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to write.
    /// - `reader`: Where the contents come from; drained to end of stream.
    /// - `fsync`: Whether the contents must reach the storage medium before this
    ///   reports success. A failed sync fails the whole operation with
    ///   `NotDurable`, leaving the destination untouched.
    pub fn createFrom(self: *Self, io: std.Io, node: *mod.Node, reader: *std.Io.Reader, fsync: bool) mod.StorageError!void {
        if (node.isDirectory()) return mod.StorageError.NotADirectory;

        const path = try self.absolutePath(node);
        defer self.allocator.free(path);

        try self.ensureParent(io, path);

        const temp = try self.temporaryPath(path);
        defer self.allocator.free(temp);

        {
            var file = std.Io.Dir.createFileAbsolute(io, temp, .{}) catch |err| {
                return Self.mapError(err);
            };
            // Registered before the drain, not after the block: a failure inside it
            // would otherwise leave the temp file behind.
            errdefer std.Io.Dir.deleteFileAbsolute(io, temp) catch |err| {
                log.warn("{s}:{d} :: leaked temp file [{s}] [{t}]", .{ @src().file, @src().line, temp, err });
            };
            defer file.close(io);

            var buffer: [Self.stream_chunk]u8 = undefined;
            var writer = file.writer(io, &buffer);
            _ = reader.streamRemaining(&writer.interface) catch |err| {
                log.debug("{s}:{d} :: drain failed [{t}]", .{ @src().file, @src().line, err });
                return mod.StorageError.Permanent;
            };
            writer.interface.flush() catch |err| {
                log.debug("{s}:{d} :: flush failed [{t}]", .{ @src().file, @src().line, err });
                return mod.StorageError.Permanent;
            };
            // The flush only moves bytes from the writer's buffer into the kernel,
            // so the sync has to follow it rather than replace it.
            if (fsync) try Self.syncFile(io, file);
        }
        errdefer std.Io.Dir.deleteFileAbsolute(io, temp) catch |err| {
            log.warn("{s}:{d} :: leaked temp file [{s}] [{t}]", .{ @src().file, @src().line, temp, err });
        };

        if (mod.is_windows) {
            std.Io.Dir.deleteFileAbsolute(io, path) catch |err| {
                log.debug("{s}:{d} :: pre-rename unlink [{t}]", .{ @src().file, @src().line, err });
            };
        }
        std.Io.Dir.renameAbsolute(temp, path, io) catch |err| return Self.mapError(err);
    }

    /// Overwrite bytes at `offset`. The asset must exist and the offset must be
    /// within it.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to overwrite.
    /// - `bytes`: The contents to lay down.
    /// - `offset`: Where the overwrite starts.
    /// - `length`: How much of `bytes` to use.
    /// - `fsync`: Whether the bytes must reach the storage medium before this
    ///   reports success. A failed sync returns `NotDurable`, and unlike `create`
    ///   the overwrite has already happened and is visible to readers.
    pub fn write(self: *Self, io: std.Io, node: *mod.Node, bytes: []const u8, offset: u64, length: mod.RangeLength, fsync: bool) mod.StorageError!void {
        var file = try self.openMutable(io, node);
        defer file.close(io);

        const stat = file.stat(io) catch |err| return Self.mapError(err);
        if (offset > stat.size) {
            log.debug("{s}:{d} :: write offset {d} beyond end {d}", .{
                @src().file, @src().line, offset, stat.size,
            });
            return mod.StorageError.Permanent;
        }

        // A cap larger than the buffer writes the buffer, not past its end.
        const count: usize = switch (length) {
            .unlimited => bytes.len,
            .bytes => |wanted| @intCast(@min(wanted, bytes.len)),
        };
        file.writePositionalAll(io, bytes[0..count], offset) catch |err| {
            return Self.mapError(err);
        };
        if (fsync) try Self.syncFile(io, file);
    }

    /// Append to the end of an asset that must already exist.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to extend.
    /// - `bytes`: The bytes to append.
    /// - `fsync`: Whether the bytes must reach the storage medium before this
    ///   reports success. A failed sync returns `NotDurable`, and the append has
    ///   already happened — retrying it would append the bytes twice.
    pub fn append(self: *Self, io: std.Io, node: *mod.Node, bytes: []const u8, fsync: bool) mod.StorageError!void {
        var file = try self.openMutable(io, node);
        defer file.close(io);

        const stat = file.stat(io) catch |err| return Self.mapError(err);
        file.writePositionalAll(io, bytes, stat.size) catch |err| return Self.mapError(err);
        if (fsync) try Self.syncFile(io, file);
    }

    /// Shrink an asset to at most `length` bytes. Never extends.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to shrink.
    /// - `length`: The size to shrink to.
    /// - `fsync`: Whether the new size must reach the storage medium before this
    ///   reports success. A failed sync returns `NotDurable`, and the asset has
    ///   already been shrunk.
    pub fn truncate(self: *Self, io: std.Io, node: *mod.Node, length: u64, fsync: bool) mod.StorageError!void {
        var file = try self.openMutable(io, node);
        defer file.close(io);

        const stat = file.stat(io) catch |err| return Self.mapError(err);
        const new_length = @min(length, stat.size);
        file.setLength(io, new_length) catch |err| return Self.mapError(err);
        if (fsync) try Self.syncFile(io, file);
    }

    /// Flush an asset's contents to the storage medium.
    ///
    /// Makes writes that already landed durable, without writing anything itself.
    /// A caller that batched several unsynced `write` or `append` calls pays one
    /// device round trip here instead of one per call.
    ///
    /// The asset must already exist. The same crash-versus-power-loss boundary as
    /// the `fsync` flag applies, and the same directory caveat: the file's contents
    /// are flushed, its directory entry is not.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to flush.
    pub fn sync(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        var file = try self.openMutable(io, node);
        defer file.close(io);
        return Self.syncFile(io, file);
    }

    /// Open a recursive walk over the regular files beneath the address.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory whose contents are walked.
    /// - Returns: An open walk; the caller must close it.
    pub fn enumerate(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!mod.FileIterator {
        const path = try self.absolutePath(node);
        errdefer self.allocator.free(path);

        var dir = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch |err| {
            return Self.mapError(err);
        };
        errdefer dir.close(io);

        return .{
            .allocator = self.allocator,
            .io = io,
            .dir = dir,
            .walker = try dir.walk(self.allocator),
            .base = path,
        };
    }

    /// Populate the node's attributes from the filesystem.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset whose attributes are filled in.
    pub fn fetchAttributes(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        const path = try self.absolutePath(node);
        defer self.allocator.free(path);

        const stat = try self.statPath(io, path) orelse return mod.StorageError.NotFound;
        const modified = Self.toSeconds(stat.mtime);

        node.size = stat.size;
        // `std.Io.File.Stat` carries no creation time, so `created` stays null on
        // disk — a documented divergence from the Swift package, which reads
        // `.creationDate`. Nothing in this package consumes it.
        node.created = null;
        node.modified = modified;

        if (stat.kind == .directory) {
            try node.setContentType(null);
        } else {
            try node.setContentType(node.inferredContentType());
        }
        const etag = try std.fmt.allocPrint(self.allocator, "{d}-{d}", .{ stat.size, modified });
        defer self.allocator.free(etag);
        try node.setEtag(etag);
    }

    /// Delete a regular file, failing if it is not there.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to delete.
    pub fn remove(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        if (node.isDirectory()) return mod.StorageError.NotADirectory;

        const path = try self.absolutePath(node);
        defer self.allocator.free(path);

        const stat = try self.statPath(io, path) orelse return mod.StorageError.NotFound;
        if (stat.kind == .directory) return mod.StorageError.NotADirectory;

        std.Io.Dir.deleteFileAbsolute(io, path) catch |err| return Self.mapError(err);
    }

    /// Whether anything exists at the path, file or directory.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset or directory to test for.
    /// - Returns: Whether anything exists at the address.
    pub fn exists(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!bool {
        const path = try self.absolutePath(node);
        defer self.allocator.free(path);
        return try self.statPath(io, path) != null;
    }

    /// Open for reading, rejecting directories and mapping absence to `NotFound`.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset being opened.
    /// - `path`: The resolved filesystem path.
    /// - Returns: An open file; the caller must close it.
    fn openRead(self: *Self, io: std.Io, node: *mod.Node, path: []const u8) mod.StorageError!std.Io.File {
        _ = self;
        if (node.isDirectory()) return mod.StorageError.NotADirectory;
        return std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_only }) catch |err| {
            return Self.mapError(err);
        };
    }

    /// Open an existing regular file for in-place mutation.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset being opened.
    /// - Returns: An open file; the caller must close it.
    fn openMutable(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!std.Io.File {
        if (node.isDirectory()) return mod.StorageError.NotADirectory;

        const path = try self.absolutePath(node);
        defer self.allocator.free(path);

        return std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_write }) catch |err| {
            return Self.mapError(err);
        };
    }

    /// Push a file's contents to the storage medium.
    ///
    /// Any failure reports `NotDurable`, never an ordinary write error.
    ///
    /// On Darwin the guarantee is "survives a crash", not "survives power loss":
    /// the bytes reach the device but not through its own write cache, which would
    /// need `F_FULLFSYNC` — and `std.Io` does not expose it.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `file`: The open file to flush.
    fn syncFile(io: std.Io, file: std.Io.File) mod.StorageError!void {
        // Deliberately not routed through `mapError`: the caller asked for
        // durability specifically, and collapsing the failure into the ordinary
        // write errors would lose the one distinction the flag exists to make.
        file.sync(io) catch |err| {
            log.warn("{s}:{d} :: sync failed [{t}]", .{ @src().file, @src().line, err });
            return mod.StorageError.NotDurable;
        };
    }

    /// Stat a path, or null when nothing is there.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `path`: The filesystem path to stat.
    /// - Returns: The file's metadata, or null when nothing is there.
    fn statPath(self: *Self, io: std.Io, path: []const u8) mod.StorageError!?std.Io.File.Stat {
        _ = self;
        var file = std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_only }) catch |err| {
            return switch (err) {
                error.FileNotFound => null,
                // A directory refuses a plain open on some platforms; fall back to
                // opening it as a directory so `exists` and `remove` can tell the
                // difference between "absent" and "not a file".
                error.IsDir => {
                    var dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch |dir_err| {
                        return switch (dir_err) {
                            error.FileNotFound => null,
                            else => Self.mapError(dir_err),
                        };
                    };
                    defer dir.close(io);
                    return dir.stat(io) catch |stat_err| Self.mapError(stat_err);
                },
                else => Self.mapError(err),
            };
        };
        defer file.close(io);
        return file.stat(io) catch |err| Self.mapError(err);
    }

    /// Create the parent directory chain for `path`.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `path`: Path whose parent directories are created.
    fn ensureParent(self: *Self, io: std.Io, path: []const u8) mod.StorageError!void {
        _ = self;
        const parent = std.fs.path.dirname(path) orelse return;
        std.Io.Dir.cwd().createDirPath(io, parent) catch |err| {
            log.debug("{s}:{d} :: cannot create parent [{s}] [{t}]", .{
                @src().file, @src().line, parent, err,
            });
            return Self.mapError(err);
        };
    }

    /// A sibling path for the atomic-create temp file. A sibling, not a temp dir,
    /// so the rename never crosses a filesystem boundary.
    ///
    /// - `path`: The destination the temp file sits beside.
    /// - Returns: A sibling path for the temp file, owned by the caller.
    fn temporaryPath(self: *Self, path: []const u8) mod.StorageError![]const u8 {
        const ticket = self.sequence.fetchAdd(1, .monotonic);
        return std.fmt.allocPrint(self.allocator, "{s}.zigstorage-{d}.tmp", .{ path, ticket });
    }

    /// The real filesystem path a `file://` node addresses.
    ///
    /// - `node`: The `file://` address to convert.
    /// - Returns: The filesystem path, owned by the caller.
    fn absolutePath(self: *Self, node: *mod.Node) mod.StorageError![]const u8 {
        const path = node.path();
        // `Node.path` strips the leading separator; on POSIX the resource is
        // rooted, while a Windows URL already carries its drive letter.
        if (mod.is_windows) return self.allocator.dupe(u8, path);
        return std.fmt.allocPrint(self.allocator, "/{s}", .{path});
    }

    /// Unix seconds from an `Io.Timestamp`.
    ///
    /// - `timestamp`: The timestamp to convert.
    /// - Returns: The timestamp in Unix seconds.
    fn toSeconds(timestamp: std.Io.Timestamp) i64 {
        return @intCast(@divTrunc(timestamp.nanoseconds, std.time.ns_per_s));
    }

    /// Translate a native failure into the closest storage error.
    ///
    /// Public because `FileIterator` maps the same failures from its own file.
    ///
    /// Without this every `errno` collapses to `Permanent`, hiding permission and
    /// retryable failures — and a file that vanishes between a check and its open
    /// would surface as `Permanent` rather than `NotFound`.
    ///
    /// - `err`: The native failure to translate.
    /// - Returns: The closest storage error.
    pub fn mapError(err: anyerror) mod.StorageError {
        return switch (err) {
            error.FileNotFound, error.BadPathName => mod.StorageError.NotFound,
            error.AccessDenied, error.PermissionDenied => mod.StorageError.Permission,
            error.IsDir, error.NotDir => mod.StorageError.NotADirectory,
            error.PathAlreadyExists => mod.StorageError.AlreadyExists,
            error.DirNotEmpty => mod.StorageError.DirectoryNotEmpty,
            error.OutOfMemory => mod.StorageError.OutOfMemory,
            error.Canceled => mod.StorageError.Cancelled,
            // Retryable: contention, exhaustion, and interruption.
            error.WouldBlock,
            error.SystemResources,
            error.ProcessFdQuotaExceeded,
            error.SystemFdQuotaExceeded,
            error.SharingViolation,
            error.PipeBusy,
            error.Unexpected,
            => mod.StorageError.Transient,
            else => mod.StorageError.Permanent,
        };
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

/// A throwaway directory under the system temp dir, removed on `deinit`.
const TempDirectory = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,

    /// Create a uniquely named throwaway directory.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `io`: I/O implementation the operation runs under.
    /// - `label`: Name fragment, so parallel tests do not collide.
    /// - Returns: The initialised value.
    fn init(allocator: std.mem.Allocator, io: std.Io, label: []const u8) !Self {
        var seed: [8]u8 = undefined;
        io.random(&seed);
        const path = try std.fmt.allocPrint(allocator, "/tmp/zigstorage-{s}-{x}", .{
            label,
            std.mem.readInt(u64, &seed, .little),
        });
        errdefer allocator.free(path);
        try std.Io.Dir.cwd().createDirPath(io, path);
        return .{ .allocator = allocator, .io = io, .path = path };
    }

    /// Remove the directory and everything under it.
    fn deinit(self: *Self) void {
        std.Io.Dir.cwd().deleteTree(self.io, self.path) catch |err| {
            log.warn("{s}:{d} :: leaked temp dir [{s}] [{t}]", .{ @src().file, @src().line, self.path, err });
        };
        self.allocator.free(self.path);
    }

    /// The `file://` URL prefix addressing this directory.
    ///
    /// - `buffer`: Where the URL is written.
    /// - Returns: The URL prefix, written into `buffer`.
    fn urlPrefix(self: Self, buffer: []u8) ![]const u8 {
        return std.fmt.bufPrint(buffer, "file://{s}", .{self.path});
    }
};

test "file backend passes the conformance suite" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try TempDirectory.init(allocator, io, "conformance");
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator);
    defer backend.deinit();

    var buffer: [128]u8 = undefined;
    const prefix = try temp.urlPrefix(&buffer);

    try mod.Conformance.runAll(mod.FileBackend, &backend, allocator, io, prefix);
}

test "file backend creates missing parent directories" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try TempDirectory.init(allocator, io, "parents");
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator);
    defer backend.deinit();

    const url = try std.fmt.allocPrint(allocator, "file://{s}/deep/nested/tree/file.bin", .{temp.path});
    defer allocator.free(url);

    var node = try mod.Node.init(allocator, url);
    defer node.deinit();

    try backend.create(io, &node, "made it", false);
    const bytes = try backend.read(io, &node, .all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("made it", bytes);
}

test "file backend leaves no temp files behind after create" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try TempDirectory.init(allocator, io, "atomic");
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator);
    defer backend.deinit();

    const url = try std.fmt.allocPrint(allocator, "file://{s}/atomic.bin", .{temp.path});
    defer allocator.free(url);

    var node = try mod.Node.init(allocator, url);
    defer node.deinit();
    // Both durability modes: the synced path takes a different route through the
    // temp-file block, so a leak there would otherwise go unnoticed.
    try backend.create(io, &node, "one", false);
    try backend.create(io, &node, "two", true);

    var directory = try std.Io.Dir.openDirAbsolute(io, temp.path, .{ .iterate = true });
    defer directory.close(io);
    var walker = try directory.walk(allocator);
    defer walker.deinit();

    var seen: usize = 0;
    while (try walker.next(io)) |entry| {
        try std.testing.expect(std.mem.indexOf(u8, entry.basename, ".tmp") == null);
        seen += 1;
    }
    try std.testing.expectEqual(1, seen);
}

test "file backend sync targets the asset, not a temp file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try TempDirectory.init(allocator, io, "synctarget");
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator);
    defer backend.deinit();

    const url = try std.fmt.allocPrint(allocator, "file://{s}/target.bin", .{temp.path});
    defer allocator.free(url);

    var node = try mod.Node.init(allocator, url);
    defer node.deinit();

    try backend.create(io, &node, "fsync", false);
    try backend.append(io, &node, " bytes", false);
    try backend.sync(io, &node);

    // The temp file only exists inside `create`, before the rename. A standalone
    // sync opens the destination path itself, so nothing transient is left and the
    // contents are the asset's own.
    var directory = try std.Io.Dir.openDirAbsolute(io, temp.path, .{ .iterate = true });
    defer directory.close(io);
    var walker = try directory.walk(allocator);
    defer walker.deinit();

    var seen: usize = 0;
    while (try walker.next(io)) |entry| {
        try std.testing.expect(std.mem.indexOf(u8, entry.basename, ".tmp") == null);
        seen += 1;
    }
    try std.testing.expectEqual(1, seen);

    const bytes = try backend.read(io, &node, .all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("fsync bytes", bytes);
}

test "file backend sync requires the asset to exist" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try TempDirectory.init(allocator, io, "syncmissing");
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator);
    defer backend.deinit();

    const url = try std.fmt.allocPrint(allocator, "file://{s}/absent.bin", .{temp.path});
    defer allocator.free(url);

    var node = try mod.Node.init(allocator, url);
    defer node.deinit();

    try std.testing.expectError(mod.StorageError.NotFound, backend.sync(io, &node));
}

test "file backend does not populate attributes on write" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try TempDirectory.init(allocator, io, "attrs");
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator);
    defer backend.deinit();

    const url = try std.fmt.allocPrint(allocator, "file://{s}/attrs.json", .{temp.path});
    defer allocator.free(url);

    var node = try mod.Node.init(allocator, url);
    defer node.deinit();

    try backend.create(io, &node, "{}", false);
    // Disk deliberately does not fill attributes in place — memory does.
    try std.testing.expectEqual(@as(?u64, null), node.size);

    try backend.fetchAttributes(io, &node);
    try std.testing.expectEqual(@as(?u64, 2), node.size);
    try std.testing.expectEqualStrings("application/json", node.content_type.?);
    try std.testing.expect(node.modified != null);
    // No creation time is available from `std.Io.File.Stat`.
    try std.testing.expectEqual(@as(?i64, null), node.created);
}

test "file backend reads a slice without loading the whole file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try TempDirectory.init(allocator, io, "slice");
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator);
    defer backend.deinit();

    const url = try std.fmt.allocPrint(allocator, "file://{s}/big.bin", .{temp.path});
    defer allocator.free(url);

    var node = try mod.Node.init(allocator, url);
    defer node.deinit();

    const payload = try allocator.alloc(u8, 200 * 1024);
    defer allocator.free(payload);
    for (payload, 0..) |*byte, index| byte.* = @intCast(index % 251);
    try backend.create(io, &node, payload, false);

    const slice = try backend.read(io, &node, .{ .offset = 100 * 1024, .length = .{ .bytes = 4 } });
    defer allocator.free(slice);
    try std.testing.expectEqualSlices(u8, payload[100 * 1024 ..][0..4], slice);
}

test "file backend streams a large asset in chunks" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try TempDirectory.init(allocator, io, "stream");
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator);
    defer backend.deinit();

    const url = try std.fmt.allocPrint(allocator, "file://{s}/stream.bin", .{temp.path});
    defer allocator.free(url);

    var node = try mod.Node.init(allocator, url);
    defer node.deinit();

    const payload = try allocator.alloc(u8, 150 * 1024);
    defer allocator.free(payload);
    @memset(payload, 'z');
    try backend.create(io, &node, payload, false);

    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    try backend.streamTo(io, &node, &sink.writer, .all);
    try std.testing.expectEqual(payload.len, sink.written().len);
}
