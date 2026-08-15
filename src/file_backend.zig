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
/// thing. A session is atomic through a temp-file-and-rename; the in-place
/// mutations (`write`, `append`, `truncate`) are not, exactly as on the Swift
/// side, and concurrent writers to one path are arbitrated by the filesystem
/// rather than by this backend.
///
/// Atomicity and durability arrive together, at the commit: `save` flushes the
/// staged temp file and renames it in one step, so the two cannot be separated and
/// neither is optional. The in-place mutations are neither atomic nor durable on
/// their own, and `save` with no session open is what makes them durable — a
/// separate call because their flush has no such ordering constraint, which lets a
/// caller batch several behind one device round trip.
///
/// One boundary bounds what any of that buys: only the file is synced, never its
/// parent directory. A crash immediately after the rename can therefore leave the
/// destination holding its *previous* contents — a lost update, never a torn or
/// zero-filled asset. Closing that window needs a directory `fsync`, which
/// `std.Io.Dir` does not expose and which has no portable spelling on Windows.
///
/// `remove` is not durable and cannot be: a durable unlink is exactly the directory
/// sync ruled out above, so deletion stays best-effort by construction.
///
/// Unlike memory, a write does **not** populate the node's attributes: that would
/// cost an extra stat per write, and a post-write stat failure would spuriously
/// fail a durable write. Disk attributes come only from `fetchAttributes`.
/// A replacement being built against a temp file, committed by `save`.
///
/// The temp file is what makes the replacement atomic: readers keep seeing the
/// destination's previous contents for the whole session, and the rename that ends
/// it is a single indivisible step.
const StagedWrite = struct {
    /// The temp file being written, a sibling of the destination.
    temp_path: []const u8,
    /// Where the temp file is renamed on commit.
    dest_path: []const u8,
    /// The open temp file.
    file: std.Io.File,
    /// The `Io` the session was opened with, kept so `deinit` can close and unlink
    /// the temp file without one being threaded through it.
    io: std.Io,
    /// Bytes staged so far, which is where `append` writes next.
    length: u64 = 0,
};

pub const FileBackend = struct {
    const Self = @This();

    /// The scheme this backend owns.
    pub const scheme: mod.Scheme = .file;

    /// Chunk size for streaming reads, so a large asset never lands in memory
    /// whole.
    const stream_chunk: usize = 64 * 1024;

    /// How many temp names to try before giving up. A collision needs a 64-bit
    /// random draw to repeat, so more than one attempt already means something is
    /// badly wrong rather than unlucky.
    const temp_attempts: u8 = 4;

    /// Distinguishes concurrent temp files during atomic creates.
    ///
    /// Process-wide rather than per-instance: a node owns its own backend, so an
    /// instance counter would restart at zero for every one of them and two nodes
    /// creating the same path would pick the same temp name, clobber each other,
    /// and race the rename.
    var sequence: std.atomic.Value(u64) = .init(0);

    allocator: std.mem.Allocator,
    /// Guards `staged`, and nothing else — the filesystem arbitrates everything a
    /// session-less operation touches.
    ///
    /// **This is the one lock in the library held across an `Io` operation**, and
    /// deliberately: a session's `append` *is* a write, so the alternative is two
    /// concurrent appends racing `staged.length` — landing on the same offset and
    /// losing an update — or one closing the temp file while the other writes to
    /// its descriptor, which lands in whatever file inherits that number next.
    /// Serialising them is the semantics, not a workaround — not a claim that
    /// waiting is cheap. `std.Io.RwLock` defers to the installed `Io`, and on
    /// `std.Io.Threaded` a waiter parks a pool thread like any other blocking
    /// wait. It is the `Io` lock rather than `std.Thread.RwLock` so that a
    /// fiber- or io_uring-driven `Io` could avoid that, and because it is
    /// cancellable.
    lock: std.Io.RwLock = .init,
    /// The replacement in progress, or null when no session is open.
    staged: ?StagedWrite = null,

    /// Create a backend over the real filesystem.
    ///
    /// Holds no root and no sandbox: a node can touch anything the process can,
    /// because the address is already an absolute path.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - Returns: The initialised value.
    pub fn init(allocator: std.mem.Allocator) Self {
        return .{ .allocator = allocator };
    }

    /// Release the backend, discarding any staged replacement.
    ///
    /// Dropping a session rather than committing it is the safe default: an
    /// uncommitted replacement was never promised to anyone.
    pub fn deinit(self: *Self) void {
        // Unlocked, unlike `close`: the backend is being destroyed, so anything
        // still holding a reference is a caller error no lock could rescue.
        self.discard();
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
            log.debug("{s}:{d} :: already open [{s}]", .{ @src().file, @src().line, node.urlString() });
            return mod.StorageError.Permanent;
        }

        const path = try self.absolutePath(node);
        errdefer self.allocator.free(path);
        try self.ensureParent(io, path);

        // Staged in a sibling temp file, so the destination is untouched for the
        // whole session and the rename that commits it never crosses a filesystem.
        //
        // Created exclusively, and named unpredictably. Without both, the name is
        // derivable from the destination and anyone who can write to that directory
        // can pre-create it as a symlink — the open would follow the link and the
        // session would write through it. Exclusivity also makes the create fail
        // rather than silently share a file with another process that guessed the
        // same name.
        var attempts: u8 = 0;
        while (true) {
            const temp = try self.temporaryPath(io, path);
            const file = std.Io.Dir.createFileAbsolute(io, temp, .{ .exclusive = true }) catch |err| {
                self.allocator.free(temp);
                attempts += 1;
                if (err == error.PathAlreadyExists and attempts < Self.temp_attempts) continue;
                return Self.mapError(err);
            };
            self.staged = .{ .temp_path = temp, .dest_path = path, .file = file, .io = io };
            return;
        }
    }

    /// End the write session without committing it, leaving the asset untouched.
    ///
    /// Whatever was staged is discarded; nothing here can overwrite the asset. Does
    /// nothing when no session is open, so it is safe to call unconditionally.
    ///
    /// Waits for any session operation already running, so it cannot close the temp
    /// file out from under one. A cancelled wait leaves the session open rather than
    /// discarding it unguarded; `deinit` releases it either way.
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

    /// Read up to `range` bytes. The result is owned by the caller.
    ///
    /// Reads positionally, so a slice of a huge file costs the slice rather than
    /// the file.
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
        // Shrinking through the allocator rather than re-slicing, because `free`
        // sizes the release from the slice it is given — returning a prefix of a
        // larger allocation would release the wrong size. `errdefer` covers the
        // original if the shrink fails.
        if (read_count == bytes.len) return bytes;
        return self.allocator.realloc(bytes, read_count);
    }

    /// Write up to `range` bytes into `writer`, without holding the asset in memory.
    ///
    /// Holds one descriptor for the whole transfer, which is what stops a commit
    /// splicing the previous contents onto the new ones part-way through.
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

    /// Overwrite bytes at `offset`. The asset must exist and the offset must be
    /// within it.
    ///
    /// The bytes are visible to readers on return but need not have reached the
    /// storage medium; `save` is what makes them durable.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to overwrite.
    /// - `bytes`: The contents to lay down.
    /// - `offset`: Where the overwrite starts.
    /// - `length`: How much of `bytes` to use.
    pub fn write(self: *Self, io: std.Io, node: *mod.Node, bytes: []const u8, offset: u64, length: u64) mod.StorageError!void {
        {
            try self.lockExclusive(io);
            defer self.lock.unlock(io);

            if (self.staged) |*staged| {
                const count = mod.Range.cap(length, bytes.len);
                if (offset > staged.length) {
                    log.debug("{s}:{d} :: staged write offset {d} beyond end {d}", .{
                        @src().file, @src().line, offset, staged.length,
                    });
                    return mod.StorageError.Permanent;
                }
                staged.file.writePositionalAll(io, bytes[0..count], offset) catch |err| {
                    return Self.mapError(err);
                };
                staged.length = @max(staged.length, offset + count);
                return;
            }
        }
        // No session: the lock guards `staged` alone, and an in-place write shares
        // nothing — it opens its own descriptor and the filesystem arbitrates.

        var file = try self.openMutable(io, node);
        defer file.close(io);

        const stat = file.stat(io) catch |err| return Self.mapError(err);
        if (offset > stat.size) {
            log.debug("{s}:{d} :: write offset {d} beyond end {d}", .{
                @src().file, @src().line, offset, stat.size,
            });
            return mod.StorageError.Permanent;
        }

        const count = mod.Range.cap(length, bytes.len);
        file.writePositionalAll(io, bytes[0..count], offset) catch |err| {
            return Self.mapError(err);
        };
    }

    /// Append to the end of an asset that must already exist.
    ///
    /// The bytes are visible to readers on return but need not have reached the
    /// storage medium; `save` is what makes them durable.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to extend.
    /// - `bytes`: The bytes to append.
    pub fn append(self: *Self, io: std.Io, node: *mod.Node, bytes: []const u8) mod.StorageError!void {
        {
            try self.lockExclusive(io);
            defer self.lock.unlock(io);

            if (self.staged) |*staged| {
                staged.file.writePositionalAll(io, bytes, staged.length) catch |err| {
                    return Self.mapError(err);
                };
                staged.length += bytes.len;
                return;
            }
        }

        var file = try self.openMutable(io, node);
        defer file.close(io);

        const stat = file.stat(io) catch |err| return Self.mapError(err);
        file.writePositionalAll(io, bytes, stat.size) catch |err| return Self.mapError(err);
    }

    /// Shrink an asset to at most `length` bytes. Never extends.
    ///
    /// The new size is visible to readers on return but need not have reached the
    /// storage medium; `save` is what makes it durable.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to shrink.
    /// - `length`: The size to shrink to.
    pub fn truncate(self: *Self, io: std.Io, node: *mod.Node, length: u64) mod.StorageError!void {
        {
            try self.lockExclusive(io);
            defer self.lock.unlock(io);

            if (self.staged) |*staged| {
                const new_length = @min(length, staged.length);
                staged.file.setLength(io, new_length) catch |err| return Self.mapError(err);
                staged.length = new_length;
                return;
            }
        }

        var file = try self.openMutable(io, node);
        defer file.close(io);

        const stat = file.stat(io) catch |err| return Self.mapError(err);
        const new_length = @min(length, stat.size);
        file.setLength(io, new_length) catch |err| return Self.mapError(err);
    }

    /// Commit a staged replacement, or flush the asset when none is staged.
    ///
    /// **With a session open this is the commit point.** The staged contents become
    /// both visible and durable together: a reader sees either the previous contents
    /// or the new ones, never a partial asset and never neither. The session ends
    /// whether this succeeds or fails, and a failure leaves the destination
    /// untouched, so a retry is safe.
    ///
    /// **With no session open** it makes writes that already landed durable, which
    /// is the only way to make `write`, `append`, and `truncate` survive a crash.
    /// Batching several under one call pays a single device round trip rather than
    /// one per mutation, and the asset must already exist.
    ///
    /// The directory caveat applies either way: the asset's contents are made
    /// durable, its directory entry is not.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to commit or flush.
    pub fn save(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        {
            // Unlocks last, after the cleanup defers below it: nothing may observe
            // a half-committed session.
            try self.lockExclusive(io);
            defer self.lock.unlock(io);

            if (self.staged) |staged| {
                // Cleared up front so every exit below ends the session exactly
                // once, including the failures.
                self.staged = null;
                defer {
                    self.allocator.free(staged.temp_path);
                    self.allocator.free(staged.dest_path);
                }
                // `commit` closes the staged file before returning, on both paths,
                // which is what lets the failure path unlink it below: Windows
                // refuses to delete a file that is still open, so the two steps
                // cannot be ordered the other way round.
                Self.commit(io, staged) catch |err| {
                    Self.discardTemp(io, staged.temp_path);
                    return err;
                };
                return;
            }
        }

        // No session, so this is the plain durability barrier — several callers may
        // flush the same asset at once and the filesystem arbitrates.
        var file = try self.openMutable(io, node);
        defer file.close(io);
        return Self.syncFile(io, file);
    }

    /// Open a recursive walk over the regular files beneath the address.
    ///
    /// Hands back a live walk rather than a list because a directory tree has no
    /// bound: collecting it first would cost the whole tree before the first
    /// result.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory whose contents are walked.
    /// - Returns: An open walk; the caller must close it.
    pub fn enumerate(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!mod.NodeIterator {
        const path = try self.absolutePath(node);
        errdefer self.allocator.free(path);

        var dir = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch |err| {
            return Self.mapError(err);
        };
        errdefer dir.close(io);

        return .{ .disk = .{
            .allocator = self.allocator,
            .io = io,
            .dir = dir,
            .walker = try dir.walk(self.allocator),
            .base = path,
            .current = .init(self.allocator),
        } };
    }

    /// Populate the node's attributes from the filesystem.
    ///
    /// Leaves `created` null: the platform stat this reaches carries no creation
    /// time, a documented divergence from the Swift package.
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
    /// Not durable, unlike a write: a crash can resurrect the entry, because
    /// making an unlink survive one needs a directory sync this library does not
    /// do.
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
    /// Directories count, unlike in `read`, because the question is presence
    /// rather than readability.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset or directory to test for.
    /// - Returns: Whether anything exists at the address.
    pub fn exists(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!bool {
        const path = try self.absolutePath(node);
        defer self.allocator.free(path);
        return try self.statPath(io, path) != null;
    }

    /// Translate a native failure into the closest storage error.
    ///
    /// Public because the disk walk in `NodeIterator` maps the same failures.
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

    /// Open for reading, rejecting directories and mapping absence to `NotFound`.
    ///
    /// The one place a read-shaped operation turns a platform error into the
    /// library's, so `read` and `streamTo` cannot classify the same failure
    /// differently.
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
    /// Never creates: an in-place mutation edits what is already stored, and
    /// creating here would silently turn a mistaken address into a new file.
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
    /// Absence is an answer rather than an error, so the callers that ask "is
    /// anything there" need no error handling at all.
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
    /// Storing an asset should not require the caller to build the tree above it
    /// first, which is what every other backend already implies.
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

    /// Take the session lock, mapping cancellation onto the storage error set.
    ///
    /// Serialises a node's session so two operations cannot race its staged state
    /// — losing a length update, or closing a temp file another is still writing
    /// to.
    ///
    /// - `io`: I/O implementation the operation runs under.
    fn lockExclusive(self: *Self, io: std.Io) mod.StorageError!void {
        self.lock.lock(io) catch return mod.StorageError.Cancelled;
    }

    /// Make a staged replacement durable and swap it in, closing the staged file
    /// either way.
    ///
    /// Either the new contents land whole or the previous ones survive untouched;
    /// a failure leaves the temp file for the caller to remove. The staged file is
    /// always closed, so the caller can unlink it on every platform.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `staged`: The replacement to commit.
    fn commit(io: std.Io, staged: StagedWrite) mod.StorageError!void {
        defer staged.file.close(io);

        // Before the rename, so the commit point is never reached with the
        // contents still only in the page cache.
        try Self.syncFile(io, staged.file);

        // The rename is the commit point. POSIX replaces atomically; Windows needs
        // the destination gone first, so a replace there is not atomic — a
        // documented platform divergence rather than a silent one.
        if (mod.is_windows) {
            // Absence is the normal case here; anything else surfaces on the
            // rename below, which is the real commit point.
            std.Io.Dir.deleteFileAbsolute(io, staged.dest_path) catch |err| {
                log.debug("{s}:{d} :: pre-rename unlink [{t}]", .{ @src().file, @src().line, err });
            };
        }
        std.Io.Dir.renameAbsolute(staged.temp_path, staged.dest_path, io) catch |err| {
            return Self.mapError(err);
        };
    }

    /// Remove a temp file that will never be committed. The staged file must
    /// already be closed.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `path`: The temp file to remove.
    fn discardTemp(io: std.Io, path: []const u8) void {
        std.Io.Dir.deleteFileAbsolute(io, path) catch |err| {
            log.warn("{s}:{d} :: leaked temp file [{s}] [{t}]", .{
                @src().file, @src().line, path, err,
            });
        };
    }

    /// End any open session, discarding whatever it staged. Called with the session
    /// lock held, or from `deinit` where there is nothing left to contend with.
    fn discard(self: *Self) void {
        const staged = self.staged orelse return;
        self.staged = null;
        // Closed before the unlink, because Windows refuses to delete a file that
        // is still open. `save` orders its failure path the same way.
        staged.file.close(staged.io);
        Self.discardTemp(staged.io, staged.temp_path);
        self.allocator.free(staged.temp_path);
        self.allocator.free(staged.dest_path);
    }

    /// A sibling path for a session's temp file, unpredictable to anyone but this
    /// process. A sibling, not a temp dir, so the rename never crosses a filesystem
    /// boundary.
    ///
    /// - `io`: I/O implementation the randomness is drawn from.
    /// - `path`: The destination the temp file sits beside.
    /// - Returns: A sibling path for the temp file, owned by the caller.
    fn temporaryPath(self: *Self, io: std.Io, path: []const u8) mod.StorageError![]const u8 {
        // The counter alone repeats across processes — every one of them starts at
        // zero — so it only orders names within this process. The random draw is
        // what makes a name unguessable and collision-free between processes.
        var seed: [8]u8 = undefined;
        io.random(&seed);
        const ticket = sequence.fetchAdd(1, .monotonic);
        return std.fmt.allocPrint(self.allocator, "{s}.zigstorage-{x}-{d}.tmp", .{
            path, std.mem.readInt(u64, &seed, .little), ticket,
        });
    }

    /// The real filesystem path a `file://` node addresses.
    ///
    /// The single translation from address to path, so the platform difference in
    /// how a path is rooted is decided once rather than at each operation.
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
    /// Attributes carry seconds because that is the resolution every backend can
    /// agree on, so the finer value is truncated once, here.
    ///
    /// - `timestamp`: The timestamp to convert.
    /// - Returns: The timestamp in Unix seconds.
    fn toSeconds(timestamp: std.Io.Timestamp) i64 {
        return @intCast(@divTrunc(timestamp.nanoseconds, std.time.ns_per_s));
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

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, url);
    defer node.deinit();

    try backend.open(io, &node);

    try backend.append(io, &node, "made it");

    try backend.save(io, &node);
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

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, url);
    defer node.deinit();
    // Both durability modes: the synced path takes a different route through the
    // temp-file block, so a leak there would otherwise go unnoticed.
    try backend.open(io, &node);
    try backend.append(io, &node, "one");
    try backend.save(io, &node);
    try backend.open(io, &node);
    try backend.append(io, &node, "two");
    try backend.save(io, &node);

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

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, url);
    defer node.deinit();

    try backend.open(io, &node);

    try backend.append(io, &node, "fsync");

    try backend.save(io, &node);
    try backend.append(io, &node, " bytes");
    try backend.save(io, &node);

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

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, url);
    defer node.deinit();

    try std.testing.expectError(mod.StorageError.NotFound, backend.save(io, &node));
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

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, url);
    defer node.deinit();

    try backend.open(io, &node);

    try backend.append(io, &node, "{}");

    try backend.save(io, &node);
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

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, url);
    defer node.deinit();

    const payload = try allocator.alloc(u8, 200 * 1024);
    defer allocator.free(payload);
    for (payload, 0..) |*byte, index| byte.* = @intCast(index % 251);
    try backend.open(io, &node);
    try backend.append(io, &node, payload);
    try backend.save(io, &node);

    const slice = try backend.read(io, &node, .{ .offset = 100 * 1024, .length = 4 });
    defer allocator.free(slice);
    try std.testing.expectEqualSlices(u8, payload[100 * 1024 ..][0..4], slice);
}

test "file backend enumerates a url-hostile filename that still addresses its file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try TempDirectory.init(allocator, io, "hostile");
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator);
    defer backend.deinit();

    // `#` would otherwise open a fragment and `?` a query, truncating the address
    // at that byte — the walk has to escape them or it names the wrong file.
    const names = [_][]const u8{ "hash%23tag.json", "q%3Fuery.json", "with%20space.json", "plain.json" };
    for (names) |name| {
        const url = try std.fmt.allocPrint(allocator, "file://{s}/{s}", .{ temp.path, name });
        defer allocator.free(url);

        var node = try mod.Node.init(allocator, io, .{ .block = .empty }, url);
        defer node.deinit();
        try backend.open(io, &node);
        try backend.append(io, &node, name);
        try backend.save(io, &node);
    }

    const directory = try std.fmt.allocPrint(allocator, "file://{s}/", .{temp.path});
    defer allocator.free(directory);
    var root = try mod.Node.init(allocator, io, .{ .block = .empty }, directory);
    defer root.deinit();

    var iterator = try backend.enumerate(io, &root);
    defer iterator.close();

    var seen: usize = 0;
    while (try iterator.next()) |url| {
        // The yielded URL is the contract: reparsing it must reach the same asset,
        // which is what a caller does with every entry a walk hands back.
        var round = try mod.Node.init(allocator, io, .{ .block = .empty }, url);
        defer round.deinit();

        const bytes = try round.read(.all);
        defer allocator.free(bytes);
        // Each asset holds its own encoded name, so reading the wrong file is a
        // mismatch rather than a silent pass.
        try std.testing.expect(std.mem.endsWith(u8, url, bytes));
        seen += 1;
    }
    try std.testing.expectEqual(names.len, seen);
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

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, url);
    defer node.deinit();

    const payload = try allocator.alloc(u8, 150 * 1024);
    defer allocator.free(payload);
    @memset(payload, 'z');
    try backend.open(io, &node);
    try backend.append(io, &node, payload);
    try backend.save(io, &node);

    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();
    try backend.streamTo(io, &node, &sink.writer, .all);
    try std.testing.expectEqual(payload.len, sink.written().len);
}
