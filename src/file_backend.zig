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
    const Self = @This();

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
    /// The asset's lock, for an exclusive session (`openExclusive`): let go
    /// when the session ends, committed or not.
    exclusive: ?std.Io.File = null,
};

/// Where a move resolved to: the address it lands at and the path behind it.
///
/// The two are carried together because a nesting move produces an address neither
/// the source nor the destination names, so the URL cannot be recovered from the
/// path afterwards — a filesystem name is arbitrary bytes and a URL is not.
const ResolvedTarget = struct {
    const Self = @This();

    /// Canonical address the asset lands at, owned by the caller.
    url: []u8,
    /// Filesystem path behind that address, owned by the caller.
    path: []const u8,
};

/// The `file://` backend: the real filesystem, addressed directly or confined.
///
/// What a caller reaches for when the asset is an ordinary file and the address is
/// the path. Reads are positional, so taking a slice of a very large file costs the
/// slice rather than the file, and a replacement is staged in a sibling temp file
/// and renamed over the destination — so a reader sees the previous contents or the
/// new ones and never a half-written asset.
///
/// **Confinement is opt-in.** Built with `init` it addresses whatever the process
/// can, which is what a trusted caller naming its own paths wants. Built with
/// `initRooted`, or narrowed later with `setRoot`, every address resolves *beneath*
/// that root and one that would climb out is refused — which is what any caller
/// taking a path from somewhere it does not control wants instead, and what
/// `container://` is built on.
pub const FileBackend = struct {
    const Self = @This();

    /// The most `read` takes from a file whose size reads 0 (`readUnsized`).
    const unsized_limit: usize = 1024 * 1024;

    /// The scheme this backend owns.
    pub const scheme: mod.Scheme = .file;

    /// Chunk size for streaming reads, so a large asset never lands in memory
    /// whole.
    const stream_chunk: usize = 64 * 1024;

    /// How a session's temp file is named, before and after its random part.
    ///
    /// Hidden on POSIX by the leading dot, and filtered out of `list` and
    /// `enumerate` everywhere by `isSidecarName`, so a session in progress never
    /// shows as an asset.
    pub const temp_prefix: []const u8 = ".zigstorage-";
    pub const temp_suffix: []const u8 = ".tmp";

    /// How an asset's lock file (`openExclusive`) ends: `temp_prefix`, a hash of
    /// the asset's name, then this. Fixed-length for the same reason a temp name
    /// is, and hidden the same way. Never removed on its own, by `remove` or
    /// `removeTemps`: a process that unlinked one while another waited on it would
    /// let a third lock a new file beside the waiter, and the two would hold "the"
    /// lock at once.
    pub const lock_suffix: []const u8 = ".lock";

    /// How many bytes of the name's SHA-256 a lock file's name carries, spelled
    /// as twice as many hex digits between `temp_prefix` and `lock_suffix`.
    const lock_hash_bytes: usize = 8;

    /// How many temp names to try before giving up. A collision needs a 64-bit
    /// random draw to repeat, so more than one attempt already means something is
    /// badly wrong rather than unlucky.
    const temp_attempts: u8 = 4;

    /// The longest link target `readLink` reads: Linux's `PATH_MAX`, on every
    /// platform, deliberately.
    ///
    /// std's `max_path_bytes` is 1024 on Darwin and 4096 on Linux, but on Windows
    /// it is a 32767-unit NT path at three WTF-8 bytes a unit, near 98 KiB of
    /// stack on every call for targets that do not occur in practice. Linux caps a
    /// target at 4095 bytes and Darwin at 1023, so on POSIX this cuts nothing; a
    /// longer Windows target is refused (`Permanent`) rather than read.
    const link_target_bytes: usize = 4096;

    /// Distinguishes concurrent temp files during atomic creates.
    ///
    /// Process-wide rather than per-instance: a node owns its own backend, so an
    /// instance counter would restart at zero for every one of them and two nodes
    /// creating the same path would pick the same temp name, clobber each other,
    /// and race the rename.
    ///
    /// `u32`, not `u64`: 32-bit targets (armv7, as on 32-bit Android) have no
    /// 64-bit atomic read-modify-write, so a `u64` counter fails to compile there.
    /// Wrapping is harmless — the random draw beside it is what keeps names unique.
    var sequence: std.atomic.Value(u32) = .init(0);

    allocator: std.mem.Allocator,
    /// Process environment, read only to resolve a `~` address.
    ///
    /// `std.Io` exposes no environment access, so this is a capability like the
    /// allocator rather than something the backend can reach for. An empty one is
    /// the honest default: a backend given no environment simply cannot resolve a
    /// home, and says so.
    environ: std.process.Environ = .{ .block = .empty },
    /// Directory every address resolves beneath, or null to address the filesystem
    /// directly. Set to confine this backend to one subtree.
    root: ?[]const u8 = null,
    /// Whether `root` was copied here and must be released.
    owns_root: bool = false,
    /// Guards `root` and `owns_root`, and nothing else.
    ///
    /// The FFI writes a call's root onto this backend while an earlier call on the
    /// same node may still be resolving through the previous one, so a reader takes
    /// its own copy under this lock rather than borrowing. Held for a copy and never
    /// across an `Io` operation.
    root_lock: std.Io.Mutex = .init,
    /// Guards `staged`, and serialises this node's in-place appends — the
    /// filesystem arbitrates everything else a session-less operation touches.
    ///
    /// **This is the one lock in the library held across an `Io` operation**, and
    /// deliberately: a session's `append` *is* a write, so the alternative is two
    /// concurrent appends racing `staged.length` — landing on the same offset and
    /// losing an update — or one closing the temp file while the other writes to
    /// its descriptor, which lands in whatever file inherits that number next. An
    /// in-place append has the same shape, reading the end and then writing at it,
    /// and is held for the same reason.
    /// Serialising them is the semantics, not a workaround — not a claim that
    /// waiting is cheap. `std.Io.RwLock` defers to the installed `Io`, and on
    /// `std.Io.Threaded` a waiter parks a pool thread like any other blocking
    /// wait. It is the `Io` lock rather than `std.Thread.RwLock` so that a
    /// fiber- or io_uring-driven `Io` could avoid that, and because it is
    /// cancellable.
    lock: std.Io.RwLock = .init,
    /// The replacement in progress, or null when no session is open.
    staged: ?StagedWrite = null,

    /// Creates a backend over the real filesystem.
    ///
    /// Holds no root and no sandbox: a node can touch anything the process can,
    /// because the address is already an absolute path.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `environ`: Process environment, read only to resolve a `~` address.
    /// - Returns: The initialised value.
    pub fn init(allocator: std.mem.Allocator, environ: std.process.Environ) Self {
        return Self{ .allocator = allocator, .environ = environ };
    }

    /// Creates a backend confined to `root`.
    ///
    /// Every address then resolves *beneath* `root` rather than against the
    /// filesystem: `file:///notes.txt` is `<root>/notes.txt`, and an address that
    /// would climb out of the subtree is refused rather than followed. This is the
    /// same arrangement `container://` uses, with the directory named by the caller
    /// instead of derived from the platform.
    ///
    /// Takes no environment, unlike `init`, and the asymmetry is the rule rather
    /// than an oversight: a rooted backend refuses a `~` address outright, since
    /// expanding one would resolve outside the very subtree the root exists to
    /// confine. There is nothing for an environment to answer here.
    ///
    /// The root is borrowed, not copied, so it must outlive the backend. `setRoot`
    /// is the copying form.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `root`: Directory every address resolves beneath.
    /// - Returns: The initialised value.
    pub fn initRooted(allocator: std.mem.Allocator, root: []const u8) Self {
        return Self{ .allocator = allocator, .root = root };
    }

    /// Confines this backend to `path`, or releases it back to the whole filesystem.
    ///
    /// The confinement lasts until it is replaced, so it holds across a session's
    /// `open`, appends, and `save`. `path` need not outlive the call, and an
    /// operation already resolving through the previous root is unaffected. Passing
    /// null removes the confinement, which is what an unrooted backend already is.
    ///
    /// - `io`: I/O implementation the lock waits through.
    /// - `path`: Directory every address should resolve beneath, or null for none.
    pub fn setRoot(self: *Self, io: std.Io, path: ?[]const u8) mod.StorageError!void {
        // Copied so the value outlives the caller's buffer, which for the FFI is a
        // C string that may be freed the moment the submitting call returns.
        const copy = if (path) |text| try self.allocator.dupe(u8, text) else null;
        self.root_lock.lockUncancelable(io);
        // The FFI states a root on every call, so an unchanged one is the common
        // case and costs no swap.
        const unchanged = if (self.root) |current|
            copy != null and std.mem.eql(u8, current, copy.?)
        else
            copy == null;
        if (unchanged) {
            self.root_lock.unlock(io);
            if (copy) |text| {
                self.allocator.free(text);
            }
            return;
        }
        const previous = if (self.owns_root) self.root else null;
        self.root = copy;
        self.owns_root = copy != null;
        self.root_lock.unlock(io);
        // No reader borrows `root`, so the old one can go as soon as it is unseen.
        if (previous) |old| {
            self.allocator.free(old);
        }
    }

    /// Copies the root this backend is confined to, or reports there is none.
    ///
    /// - `io`: I/O implementation the lock waits through.
    /// - Returns: The root, owned by the caller, or null when unconfined.
    pub fn rootCopy(self: *Self, io: std.Io) mod.StorageError!?[]const u8 {
        self.root_lock.lockUncancelable(io);
        defer self.root_lock.unlock(io);
        const root = self.root orelse return null;
        return try self.allocator.dupe(u8, root);
    }

    /// Releases the backend, discarding any staged replacement and any owned root.
    ///
    /// Dropping a session rather than committing it is the safe default: an
    /// uncommitted replacement was never promised to anyone.
    pub fn deinit(self: *Self) void {
        if (self.owns_root) {
            if (self.root) |old| {
                self.allocator.free(old);
            }
        }
        self.owns_root = false;
        self.root = null;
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
        if (node.isDirectory()) {
            return mod.StorageError.NotADirectory;
        }
        const path = try self.absolutePath(io, node);
        return self.stage(io, node, path, null);
    }

    /// Begins an exclusive session: waits for the asset's lock, then stages a
    /// replacement as `open` does.
    ///
    /// No other exclusive session on the asset, on any node in this process or
    /// another, opens until this one ends — `save` or `close` lets the lock go —
    /// so what `read` returns meanwhile is what the commit replaces, and a
    /// read-modify-write loses nothing. The lock is an exclusive OS lock
    /// (`flock`, `LockFileEx`) on a lock file beside the asset, never on the
    /// asset itself: the commit renames a new file onto the address, so a lock on
    /// the old one would no longer stand for it. Advisory, so a plain session or
    /// an in-place write is not held off. The OS lets it go when its holder
    /// exits, so a crash leaves nothing stale. A cancelled wait ends with
    /// `Cancelled` where the `Io` interrupts a blocked call, as `std.Io.Threaded`
    /// does on POSIX. A lock file that is a link, or not a regular file, is refused
    /// with `Permission`. Two spellings of one name on a case-insensitive volume
    /// take two locks.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to replace.
    pub fn openExclusive(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        if (node.isDirectory()) {
            return mod.StorageError.NotADirectory;
        }
        {
            // Refused before the wait: a second lock from this node would wait
            // on its own first one for ever.
            try self.lockExclusive(io);
            defer self.lock.unlock(io);
            if (self.staged != null) {
                log.debug("{s}:{d} :: already open [{s}]", .{ @src().file, @src().line, node.urlString() });
                return mod.StorageError.Permanent;
            }
        }
        // Resolved once, for the lock and the session both: resolved twice, a link
        // swapped in between could set them on two different files.
        const path = try self.absolutePath(io, node);
        // Waited for outside `self.lock`, which this node's other operations need.
        const held = self.lockAsset(io, node, path) catch |err| {
            self.allocator.free(path);
            return err;
        };
        errdefer held.close(io);
        return self.stage(io, node, path, held);
    }

    /// Stages a replacement of the asset at `path`, for `open` and `openExclusive`.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to replace.
    /// - `path`: The asset's resolved filesystem path, which the session takes
    ///   over; freed here on a failure.
    /// - `exclusive`: The asset's lock, which the session takes over once it is
    ///   staged; the caller's to let go on a failure.
    fn stage(self: *Self, io: std.Io, node: *mod.Node, path: []const u8, exclusive: ?std.Io.File) mod.StorageError!void {
        errdefer self.allocator.free(path);

        try self.lockExclusive(io);
        defer self.lock.unlock(io);

        if (self.staged != null) {
            log.debug("{s}:{d} :: already open [{s}]", .{ @src().file, @src().line, node.urlString() });
            return mod.StorageError.Permanent;
        }

        try Self.ensureParent(io, path);

        // The rename that commits replaces the destination's inode, and its mode
        // with it, so a replacement takes the permissions of what it replaces — a
        // `0600` file must not come back `0644`, nor be readable as `0644` while it
        // is staged. A new asset takes the node's `create_mode`, else the platform
        // default, as any create does.
        const wanted = try Self.tempPermissions(io, node, path);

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
            const file = std.Io.Dir.createFileAbsolute(io, temp, .{
                .exclusive = true,
                .permissions = wanted orelse .default_file,
            }) catch |err| {
                self.allocator.free(temp);
                attempts += 1;
                if (err == error.PathAlreadyExists and attempts < Self.temp_attempts) {
                    continue;
                }
                return Self.mapError(err);
            };
            // `umask` can only narrow the create, so the exact mode is set as well.
            if (wanted) |permissions| {
                file.setPermissions(io, permissions) catch |err| {
                    file.close(io);
                    Self.discardTemp(io, temp);
                    self.allocator.free(temp);
                    return Self.mapError(err);
                };
            }
            self.staged = .{
                .temp_path = temp,
                .dest_path = path,
                .file = file,
                .io = io,
                .exclusive = exclusive,
            };
            return;
        }
    }

    /// Ends the write session without committing it, leaving the asset untouched.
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

    /// Reports whether a replacement is staged and awaiting `save`.
    ///
    /// Advisory: unlocked, and stale the moment it returns even if it were not,
    /// since another operation may commit or discard the session immediately after.
    ///
    /// - Returns: Whether a session is open.
    pub fn isOpen(self: *const Self) bool {
        return self.staged != null;
    }

    /// Reads up to `range` bytes of the addressed file.
    ///
    /// The result is owned by the caller. Read positionally, so a slice of a huge file
    /// costs the slice rather than the file, and a range running past the end yields
    /// what is there rather than failing. Fails with `NotFound` when the file is
    /// absent, `NotADirectory` on a directory address, `Unsupported` on a named pipe,
    /// and `Permission` when the process cannot open it. Nothing prevents another writer
    /// reaching the same inode mid-read, so a concurrent in-place write can land inside
    /// the result.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to read.
    /// - `range`: The byte range to read; defaults to the whole asset.
    /// - Returns: The bytes read, zero-based and owned by the caller.
    pub fn read(self: *Self, io: std.Io, node: *mod.Node, range: mod.Range) mod.StorageError![]u8 {
        const path = try self.absolutePath(io, node);
        defer self.allocator.free(path);

        var file = try Self.openRead(io, node, path);
        defer file.close(io);

        const stat = file.stat(io) catch |err| return Self.mapError(err);
        // procfs and sysfs files report size 0 and still have contents.
        if (stat.size == 0) {
            return self.readUnsized(io, file, range);
        }
        const clamped = range.clamp(stat.size);
        const count: usize = @intCast(clamped.count);

        const bytes = try self.allocator.alloc(u8, count);
        errdefer self.allocator.free(bytes);
        if (count == 0) {
            return bytes;
        }

        const read_count = file.readPositionalAll(io, bytes, clamped.start) catch |err| {
            return Self.mapError(err);
        };
        // A short read means the file shrank under us; hand back what is real.
        // Shrinking through the allocator rather than re-slicing, because `free`
        // sizes the release from the slice it is given — returning a prefix of a
        // larger allocation would release the wrong size. `errdefer` covers the
        // original if the shrink fails.
        if (read_count == bytes.len) {
            return bytes;
        }
        return self.allocator.realloc(bytes, read_count);
    }

    /// Reads a file whose size reads 0 to its end, as `read` does by size: a
    /// procfs or sysfs file (`/proc/<pid>/cmdline`) has contents its size
    /// doesn't show. Bounded by `range` and by `unsized_limit`, since a device
    /// such as `/dev/zero` never ends. An empty regular file reads as empty.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `file`: The open file.
    /// - `range`: The byte range to read.
    /// - Returns: The bytes read, owned by the caller.
    fn readUnsized(self: *Self, io: std.Io, file: std.Io.File, range: mod.Range) mod.StorageError![]u8 {
        const limit: usize = @intCast(@min(range.length, unsized_limit));
        var bytes: std.ArrayList(u8) = .empty;
        errdefer bytes.deinit(self.allocator);
        var offset = range.offset;
        var chunk: [4096]u8 = undefined;
        while (bytes.items.len < limit) {
            const want = @min(chunk.len, limit - bytes.items.len);
            const count = file.readPositional(io, &.{chunk[0..want]}, offset) catch |err| return Self.mapError(err);
            if (count == 0) {
                break;
            }
            try bytes.appendSlice(self.allocator, chunk[0..count]);
            offset += count;
        }
        return bytes.toOwnedSlice(self.allocator);
    }

    /// Writes up to `range` bytes into `sink`, without holding the asset in memory.
    ///
    /// Holds one descriptor for the whole transfer, which is what stops a commit
    /// splicing the previous contents onto the new ones part-way through.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to stream.
    /// - `sink`: Where the bytes are written.
    /// - `range`: The byte range to stream; defaults to the whole asset.
    pub fn streamTo(self: *Self, io: std.Io, node: *mod.Node, sink: *std.Io.Writer, range: mod.Range) mod.StorageError!void {
        const path = try self.absolutePath(io, node);
        defer self.allocator.free(path);

        var file = try Self.openRead(io, node, path);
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
            if (got == 0) {
                break;
            }
            sink.writeAll(buffer[0..got]) catch |err| {
                log.debug("{s}:{d} :: stream failed [{t}]", .{ @src().file, @src().line, err });
                return mod.StorageError.Permanent;
            };
            offset += got;
            remaining -= got;
        }
    }

    /// Overwrites bytes at `offset` in an existing file.
    ///
    /// The asset must exist and the offset must be within it: a write never creates,
    /// and one starting past the end fails rather than leaving a sparse hole.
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

    /// Appends to the end of an asset that must already exist.
    ///
    /// The bytes are visible to readers on return but need not have reached the
    /// storage medium; `save` is what makes them durable. Two appends through this
    /// node both land, in an undefined order; two through different nodes at one
    /// path can still overwrite each other, since `std.Io` has no `O_APPEND`.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to extend.
    /// - `bytes`: The bytes to append.
    pub fn append(self: *Self, io: std.Io, node: *mod.Node, bytes: []const u8) mod.StorageError!void {
        // Held across the in-place branch too, not only the session one: the end is
        // read and then written at, and two appends reading the same end would land
        // on one offset and lose the first.
        try self.lockExclusive(io);
        defer self.lock.unlock(io);

        if (self.staged) |*staged| {
            staged.file.writePositionalAll(io, bytes, staged.length) catch |err| {
                return Self.mapError(err);
            };
            staged.length += bytes.len;
            return;
        }

        var file = try self.openMutable(io, node);
        defer file.close(io);

        const stat = file.stat(io) catch |err| return Self.mapError(err);
        file.writePositionalAll(io, bytes, stat.size) catch |err| return Self.mapError(err);
    }

    /// Shrinks an asset to at most `length` bytes.
    ///
    /// Truncation is shrink-only: a length at or past the current size is a no-op
    /// rather than a zero-extension, so a caller capping an asset it has not measured
    /// cannot accidentally grow it.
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

    /// Commits a staged replacement, or flushes the asset when none is staged.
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
                    // After the commit, or its failure: the lock outlasts the write.
                    if (staged.exclusive) |held| {
                        held.close(io);
                    }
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

    /// Opens a recursive walk over the regular files beneath the address.
    ///
    /// Hands back a live walk rather than a list because a directory tree has no
    /// bound: collecting it first would cost the whole tree before the first
    /// result.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory whose contents are walked.
    /// - Returns: An open walk; the caller must close it.
    pub fn enumerate(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!mod.NodeIterator {
        const path = try self.absolutePath(io, node);
        errdefer self.allocator.free(path);

        var dir = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch |err| {
            return Self.mapError(err);
        };
        errdefer dir.close(io);

        return mod.NodeIterator{ .disk = .{
            .allocator = self.allocator,
            .io = io,
            .dir = dir,
            .walker = try dir.walk(self.allocator),
            .base = path,
            .current = .init(self.allocator),
        } };
    }

    /// Populates the node's attributes from the filesystem.
    ///
    /// Leaves `created` null: the platform stat this reaches carries no creation
    /// time, a documented divergence from the Swift package.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset whose attributes are filled in.
    pub fn fetchAttributes(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        const path = try self.absolutePath(io, node);
        defer self.allocator.free(path);

        const stat = try Self.statPath(io, path) orelse return mod.StorageError.NotFound;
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
        const etag = try self.allocator.print("{d}-{d}", .{ stat.size, modified });
        defer self.allocator.free(etag);
        try node.setEtag(etag);
    }

    /// Deletes a regular file, failing if it is not there.
    ///
    /// Not durable, unlike a write: a crash can resurrect the entry, because
    /// making an unlink survive one needs a directory sync this library does not
    /// do.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to delete.
    pub fn remove(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        if (node.isDirectory()) {
            return mod.StorageError.NotADirectory;
        }

        const path = try self.absoluteLinkPath(io, node);
        defer self.allocator.free(path);

        // The leaf itself, not what it points at: a link is unlinked as the entry it
        // is, so a dangling one — which a following stat reports as absent — can be
        // removed, and so can one pointing at a directory, as `rm` would.
        const stat = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| return Self.mapError(err);
        if (stat.kind == .directory) {
            return mod.StorageError.NotADirectory;
        }

        std.Io.Dir.deleteFileAbsolute(io, path) catch |err| return Self.mapError(err);
    }

    /// Moves the asset to `dest`, returning the address it landed at.
    ///
    /// `mv`'s rule: a destination that already exists **as a directory** takes the
    /// source inside it, and anything else is a rename onto the destination itself.
    /// Which of the two happens is decided from the destination's state at the
    /// moment of the call, so it is not something a caller can guarantee from the
    /// two addresses alone — the destination can be created or removed between the
    /// stat and the rename.
    ///
    /// Same-device, this is one `rename(2)`: the inode is relinked, so the move is
    /// atomic and costs nothing whatever the asset's size. Across a mount boundary
    /// `rename` cannot work at all, and the copy that replaces it stages into a
    /// sibling temp file and commits by renaming, so the destination is still never
    /// half-written — but the pair is no longer atomic, and a directory has no such
    /// fallback at all because removing the source tree is the recursive delete this
    /// library does not have.
    ///
    /// The mtime is touched on success, so a move registers as a mutation and the
    /// etag moves with it. This diverges from `mv`, which preserves it. A touch that
    /// fails does not fail the move: the asset has moved, and the timestamp is a
    /// property of the operation rather than the operation itself.
    ///
    /// Not durable, for the same reason `remove` is not: only a parent-directory
    /// sync would make a rename survive a crash, and that has no spelling here.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to move.
    /// - `dest`: Where to move it; a directory address takes it inside.
    /// - Returns: The canonical address the asset landed at, owned by the caller.
    pub fn move(self: *Self, io: std.Io, node: *mod.Node, dest: *mod.Node) mod.StorageError![]u8 {
        // The destination is resolved through *this* backend too, which is only
        // correct because the roots have to match.
        const dest_root = switch (dest.backend) {
            .file => |*backend| try backend.rootCopy(io),
            else => return mod.StorageError.InvalidUrl,
        };
        defer if (dest_root) |text| {
            self.allocator.free(text);
        };
        const own_root = try self.rootCopy(io);
        defer if (own_root) |text| {
            self.allocator.free(text);
        };
        if (!Self.sameRoot(own_root, dest_root)) {
            log.debug("{s}:{d} :: move between differently rooted backends", .{ @src().file, @src().line });
            return mod.StorageError.InvalidUrl;
        }

        const source_path = try self.absolutePath(io, node);
        defer self.allocator.free(source_path);
        const source = try Self.statPath(io, source_path) orelse return mod.StorageError.NotFound;

        // A directory can be addressed without the trailing slash that marks one, and
        // the stat above already knows which it is — so the nested spelling comes from
        // what is on disk rather than from how the caller happened to write it.
        const source_is_directory = node.isDirectory() or source.kind == .directory;

        const target = try self.resolveTarget(io, node, dest, source_is_directory);
        errdefer self.allocator.free(target.url);
        defer self.allocator.free(target.path);

        // `rename(2)` treats a move onto the same path as a no-op, and the fallback
        // paths are not so forgiving — a copy-then-delete would delete exactly what
        // it had just written. Compared after resolution, because nesting is what
        // makes two different-looking addresses converge on one asset.
        if (std.mem.eql(u8, source_path, target.path)) {
            return target.url;
        }

        // A directory cannot move inside itself — `rename(2)` refuses it with
        // `EINVAL`, which reaches no storage error of its own — so it is refused
        // here as the malformed request it is, on the same terms as `memory://`.
        if (source_is_directory and Self.isInside(Self.withoutTrailingSeparator(source_path), target.path)) {
            log.debug("{s}:{d} :: a directory cannot move inside itself [{s}]", .{ @src().file, @src().line, target.path });
            return mod.StorageError.InvalidUrl;
        }

        // `mv` refuses rather than building the tree, and so does this. A session
        // creates its parents; a move does not, which is the one place the two
        // disagree.
        try Self.requireParent(io, target.path);

        // Atomic wherever the session commit is, through the same replace.
        mod.Platform.replace(io, source_path, target.path) catch |err| switch (err) {
            // Not an error the caller should ever see: the two paths simply sit on
            // different filesystems, which is routine wherever a mount point falls
            // inside a tree that looks like one.
            error.CrossDevice => {
                if (source_is_directory) {
                    log.debug("{s}:{d} :: cross-device directory move", .{ @src().file, @src().line });
                    return mod.StorageError.Unsupported;
                }
                try self.copyAcrossDevices(io, source_path, target.path);
            },
            else => return Self.mapError(err),
        };

        Self.touch(io, target.path);
        return target.url;
    }

    /// Reports the bytes free to this user on the volume holding the path.
    ///
    /// A path that does not exist yet (a directory about to be created) reports
    /// its nearest existing ancestor's volume. Answered on Darwin only; other
    /// platforms report null, for unknown, once the address has resolved — so an
    /// address escaping its root is `InvalidUrl` everywhere. A path the process
    /// cannot reach is `Permission` rather than a measurement of some ancestor,
    /// which could sit on a different volume.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address whose volume to measure.
    /// - Returns: The available bytes, or null when the platform does not say.
    pub fn availableSpace(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!?u64 {
        const path = try self.absolutePath(io, node);
        defer self.allocator.free(path);
        return mod.Platform.availableSpace(self.allocator, path);
    }

    /// Reports whether anything exists at the path, file or directory.
    ///
    /// Directories count, unlike in `read`, because the question is presence
    /// rather than readability.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset or directory to test for.
    /// - Returns: Whether anything exists at the address.
    pub fn exists(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!bool {
        const path = try self.absolutePath(io, node);
        defer self.allocator.free(path);
        return try Self.statPath(io, path) != null;
    }

    /// Creates the addressed directory and every missing parent above it.
    ///
    /// Succeeds when the directory is already there. The parents take the platform
    /// default; a non-null `mode` is set on the leaf *after* creation, and on an
    /// existing leaf too, so the umask cannot narrow it. Fails with `NotADirectory`
    /// when a file occupies the address or one of its parents.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory to create.
    /// - `mode`: The POSIX mode for the leaf, or null for the platform default.
    pub fn createDirectory(self: *Self, io: std.Io, node: *mod.Node, mode: ?u32) mod.StorageError!void {
        const path = try self.absolutePath(io, node);
        defer self.allocator.free(path);
        const target = Self.withoutTrailingSeparator(path);

        if (try Self.statPath(io, target)) |stat| {
            if (stat.kind != .directory) {
                log.debug("{s}:{d} :: an asset occupies the directory address [{s}]", .{
                    @src().file, @src().line, target,
                });
                return mod.StorageError.NotADirectory;
            }
        } else {
            std.Io.Dir.cwd().createDirPath(io, target) catch |err| {
                log.debug("{s}:{d} :: cannot create directory [{s}] [{t}]", .{
                    @src().file, @src().line, target, err,
                });
                return Self.mapError(err);
            };
        }

        const bits = mode orelse return;
        try mod.Platform.setMode(io, target, bits);
    }

    /// Sets the POSIX mode of the addressed file or directory.
    ///
    /// Fails with `NotFound` when nothing is there. On Windows, which has no POSIX
    /// mode, it succeeds without acting once the address is known to exist.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset or directory whose mode is set.
    /// - `mode`: The POSIX mode to apply; only the permission bits are used.
    pub fn setPermissions(self: *Self, io: std.Io, node: *mod.Node, mode: u32) mod.StorageError!void {
        const path = try self.absolutePath(io, node);
        defer self.allocator.free(path);

        if (try Self.statPath(io, path) == null) {
            return mod.StorageError.NotFound;
        }
        try mod.Platform.setMode(io, path, mode);
    }

    /// Removes the addressed directory and everything beneath it.
    ///
    /// The leaf is examined without following links, so an address naming a link to
    /// a directory is `NotADirectory` rather than a way to empty whatever it points
    /// at; inside the tree every link is unlinked, never descended. An empty path,
    /// one whose last segment is `.` or `..`, or one resolving to a filesystem root,
    /// is refused with `InvalidUrl`. Not atomic and not durable.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory to remove.
    pub fn removeTree(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        // An empty path is the filesystem root, the home, or a rooted backend's own
        // root — never something a caller means to empty by accident.
        const trimmed = std.mem.trimEnd(u8, node.path(), "/");
        if (trimmed.len == 0) {
            log.debug("{s}:{d} :: refusing to remove a root [{s}]", .{ @src().file, @src().line, node.urlString() });
            return mod.StorageError.InvalidUrl;
        }
        // Nor is a `.` or `..` leaf, which names its parent or grandparent under a
        // spelling the check above cannot see: `<root>/.` is the root itself, and
        // `deleteTree` on it empties every child before failing on the last step.
        const leaf = std.Io.Dir.path.basenamePosix(trimmed);
        if (std.mem.eql(u8, leaf, ".") or std.mem.eql(u8, leaf, "..")) {
            log.debug("{s}:{d} :: refusing a relative leaf [{s}]", .{ @src().file, @src().line, node.urlString() });
            return mod.StorageError.InvalidUrl;
        }

        const path = try self.absoluteLinkPath(io, node);
        defer self.allocator.free(path);
        const target = Self.withoutTrailingSeparator(path);
        if (std.Io.Dir.path.dirname(target) == null) {
            log.debug("{s}:{d} :: refusing to remove a filesystem root [{s}]", .{ @src().file, @src().line, target });
            return mod.StorageError.InvalidUrl;
        }

        const stat = std.Io.Dir.cwd().statFile(io, target, .{ .follow_symlinks = false }) catch |err| {
            return Self.mapError(err);
        };
        if (stat.kind != .directory) {
            return mod.StorageError.NotADirectory;
        }

        // `deleteTree` opens every subdirectory without following links and unlinks
        // a link as the entry it is, which is what keeps the removal inside the tree.
        std.Io.Dir.cwd().deleteTree(io, target) catch |err| {
            log.debug("{s}:{d} :: tree removal failed [{s}] [{t}]", .{ @src().file, @src().line, target, err });
            return Self.mapError(err);
        };
    }

    /// Opens the addressed file as a raw handle, which the caller closes.
    ///
    /// `read` opens it read-only; `write` write-only from the start, emptied first
    /// with `truncate`; `append` write-only from the end it has now — placed once,
    /// since `std.Io` has no `O_APPEND`. With `create` a missing file, and any
    /// missing parent, is made, with the node's `create_mode`; a file already
    /// there, made by another process meanwhile included, keeps its own mode, and
    /// a dangling link is `NotFound` rather than created through. Without
    /// `create` a missing file is `NotFound`. The session check is
    /// `Node.openFile`'s, before this is reached.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The file to open.
    /// - `options`: The mode, and whether to create or truncate.
    /// - Returns: The open file; the caller must close it.
    pub fn openFile(self: *Self, io: std.Io, node: *mod.Node, options: mod.OpenFileOptions) mod.StorageError!std.Io.File {
        if (node.isDirectory()) {
            return mod.StorageError.NotADirectory;
        }
        const path = try self.absolutePath(io, node);
        defer self.allocator.free(path);

        if (options.create) {
            try Self.ensureParent(io, path);
            // Made, never emptied, here: `truncate` belongs to the write mode alone.
            // Exclusively, so a file another process made since nothing was there
            // is opened as it stands rather than re-moded, and a link is never
            // created through.
            const permissions = Self.createPermissions(node);
            if (std.Io.Dir.createFileAbsolute(io, path, .{
                .exclusive = true,
                .truncate = false,
                .permissions = permissions orelse .default_file,
            })) |made| {
                defer made.close(io);
                // `umask` can only narrow the create, so the exact mode is set as
                // well, on the handle rather than by a path that could be swapped.
                if (permissions) |exact| {
                    made.setPermissions(io, exact) catch |err| return Self.mapError(err);
                }
            } else |err| if (err != error.PathAlreadyExists) {
                return Self.mapError(err);
            }
        }

        const file = std.Io.Dir.openFileAbsolute(io, path, .{
            .mode = if (options.writes()) .write_only else .read_only,
            .allow_directory = false,
        }) catch |err| return Self.mapError(err);
        errdefer file.close(io);

        switch (options.mode) {
            .read => {},
            .write => if (options.truncate) {
                file.setLength(io, 0) catch |err| return Self.mapError(err);
            },
            .append => {
                // `stat`, not `length`: Zig's `File.length` calls the raw `statx`
                // syscall, which Linux before 4.11 lacks (`ENOSYS`, an Android TV on
                // 4.9), while `stat` goes through libc, whose `statx` falls back.
                const end = (file.stat(io) catch |err| return Self.mapError(err)).size;
                // The descriptor's own offset, which a child handed this file inherits.
                var unbuffered: [0]u8 = .{};
                var positioner = file.writerStreaming(io, &unbuffered);
                positioner.seekToUnbuffered(end) catch |err| return Self.mapError(err);
            },
        }
        return file;
    }

    /// Resolves the addressed file or directory to its canonical `file://` address.
    ///
    /// Every symbolic link is followed. Unrooted, the address is the real path; a
    /// rooted backend answers an address beneath its root, and refuses with
    /// `InvalidUrl` an address whose links lead out of it.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address to resolve.
    /// - Returns: The canonical URL, owned by the caller.
    pub fn resolveLinks(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError![]u8 {
        const real = try self.realPathOwned(io, node);
        defer self.allocator.free(real);
        const is_directory = Self.isDirectoryPath(io, real);

        var text: std.Io.Writer.Allocating = .init(self.allocator);
        defer text.deinit();
        const confined = try self.rootCopy(io);
        defer if (confined) |root| {
            self.allocator.free(root);
        };
        if (confined) |root| {
            const inside = try self.beneath(io, root, real);
            mod.NodeUrl.writePathUrl(&text.writer, "file", inside, is_directory) catch return mod.StorageError.OutOfMemory;
        } else {
            mod.NodeUrl.writeFileUrl(&text.writer, real, is_directory) catch return mod.StorageError.OutOfMemory;
        }
        return text.toOwnedSlice() catch mod.StorageError.OutOfMemory;
    }

    /// Reads the target of the symbolic link at the address, without following it.
    ///
    /// The leaf is examined as the entry it is, so a dangling link answers its
    /// target as well as a live one does.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address of the link.
    /// - Returns: The target as the link stores it (relative or absolute), owned
    ///   by the caller; null when the entry is not a link. `NotFound` when
    ///   nothing is there, `Permanent` for a target of `link_target_bytes` or more.
    pub fn readLink(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!?[]u8 {
        if (node.isDirectory()) {
            return mod.StorageError.NotADirectory;
        }
        const path = try self.absoluteLinkPath(io, node);
        defer self.allocator.free(path);
        // One call answers both questions: an entry that is no link is `NotLink`,
        // where a stat first could see a link that is gone by the read.
        var buffer: [Self.link_target_bytes]u8 = undefined;
        const length = std.Io.Dir.readLinkAbsolute(io, path, &buffer) catch |err| switch (err) {
            error.NotLink => return null,
            else => return Self.mapError(err),
        };
        // `readlink(2)` truncates silently rather than failing, so a full buffer
        // may hold only the start of a target; Windows says `NameTooLong` itself.
        if (length == buffer.len) {
            log.debug("{s}:{d} :: link target past {d} bytes [{s}]", .{ @src().file, @src().line, buffer.len, path });
            return mod.StorageError.Permanent;
        }
        return self.allocator.dupe(u8, buffer[0..length]) catch mod.StorageError.OutOfMemory;
    }

    /// Makes the address a symbolic link to `target`, atomically.
    ///
    /// The link is made beside the address under a session's temp name and
    /// renamed over it, so whatever entry was there (a link or an asset) is
    /// replaced in one step and a reader never finds the address missing. A
    /// directory there is `NotADirectory`. `target` is stored as given, relative
    /// or absolute, and need not exist. A rooted backend refuses with
    /// `Unsupported`: a link's target is not confined to the root.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address the link takes.
    /// - `target`: What the link points at; empty is `InvalidUrl`.
    pub fn createLink(self: *Self, io: std.Io, node: *mod.Node, target: []const u8) mod.StorageError!void {
        if (node.isDirectory()) {
            return mod.StorageError.NotADirectory;
        }
        if (target.len == 0) {
            return mod.StorageError.InvalidUrl;
        }
        if (try self.rootCopy(io)) |root| {
            defer self.allocator.free(root);
            log.debug("{s}:{d} :: no links inside a root [{s}] [{s}]", .{ @src().file, @src().line, root, node.urlString() });
            return mod.StorageError.Unsupported;
        }
        const path = try self.absoluteLinkPath(io, node);
        defer self.allocator.free(path);
        if (std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })) |stat| {
            if (stat.kind == .directory) {
                return mod.StorageError.NotADirectory;
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return Self.mapError(err),
        }
        // A taken name is retried as a session's temp file is: only a collision,
        // and only `temp_attempts` times, since a repeat means more than bad luck.
        var attempts: u8 = 0;
        const temporary = while (true) {
            const candidate = try self.temporaryPath(io, path);
            std.Io.Dir.cwd().symLink(io, target, candidate, .{}) catch |err| {
                self.allocator.free(candidate);
                attempts += 1;
                if (err == error.PathAlreadyExists and attempts < Self.temp_attempts) {
                    continue;
                }
                return Self.mapError(err);
            };
            break candidate;
        };
        defer self.allocator.free(temporary);
        mod.Platform.replace(io, temporary, path) catch |err| {
            Self.discardTemp(io, temporary);
            return Self.mapError(err);
        };
    }

    /// Resolves the addressed path through every symbolic link.
    ///
    /// Public because `container://` resolves its addresses through this backend and
    /// re-addresses the result in its own scheme.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address to resolve.
    /// - Returns: The real path, owned by the caller; `NotFound` for nothing there or a dangling link.
    pub fn realPathOwned(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError![]u8 {
        const path = try self.absolutePath(io, node);
        defer self.allocator.free(path);
        const real = std.Io.Dir.realPathFileAbsoluteAlloc(io, Self.withoutTrailingSeparator(path), self.allocator) catch |err| {
            log.debug("{s}:{d} :: cannot resolve [{s}] [{t}]", .{ @src().file, @src().line, path, err });
            return Self.mapError(err);
        };
        defer self.allocator.free(real);
        return self.allocator.dupe(u8, real) catch mod.StorageError.OutOfMemory;
    }

    /// Reports the part of a real path beneath a root's own real path.
    ///
    /// Public for the same reason as `realPathOwned`.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `root`: The root, which may itself sit behind a link.
    /// - `real`: A real path.
    /// - Returns: The path beneath the root, borrowed from `real`; `InvalidUrl` when it is not beneath it.
    pub fn beneath(self: *Self, io: std.Io, root: []const u8, real: []const u8) mod.StorageError![]const u8 {
        const real_root = std.Io.Dir.realPathFileAbsoluteAlloc(io, root, self.allocator) catch |err| return Self.mapError(err);
        defer self.allocator.free(real_root);
        if (std.mem.eql(u8, real, real_root)) {
            return real[real.len..];
        }
        if (!Self.isInside(real_root, real)) {
            log.debug("{s}:{d} :: links lead out of the root [{s}] [{s}]", .{ @src().file, @src().line, root, real });
            return mod.StorageError.InvalidUrl;
        }
        return real[real_root.len + 1 ..];
    }

    /// Refuses a path whose links lead out of `root`.
    ///
    /// The lexical check sees only the spelling, and every open, stat and chmod
    /// follows links — so a link inside a rooted tree pointing out of it was a way
    /// through. The deepest component that exists is resolved and must sit beneath
    /// the root's own real path; a component that exists but cannot be resolved, a
    /// dangling link, is refused too, since what it would create cannot be checked.
    /// A link swapped in after the check can still race it.
    ///
    /// - `io`: I/O implementation the resolution runs under.
    /// - `root`: The root the path was joined onto.
    /// - `path`: The joined path.
    /// - `follows_leaf`: Whether a link at `path` itself is followed by the operation.
    pub fn requireBeneath(self: *Self, io: std.Io, root: []const u8, path: []const u8, follows_leaf: bool) mod.StorageError!void {
        // Nothing can exist beneath a root that does not, so there is no link to find.
        const real_root = std.Io.Dir.realPathFileAbsoluteAlloc(io, root, self.allocator) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return Self.mapError(err),
        };
        defer self.allocator.free(real_root);

        const trimmed = Self.withoutTrailingSeparator(path);
        var candidate: []const u8 = if (follows_leaf) trimmed else std.Io.Dir.path.dirname(trimmed) orelse return;
        while (true) {
            const real = std.Io.Dir.realPathFileAbsoluteAlloc(io, candidate, self.allocator) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => {
                    // Absent outright, or present as something that resolves to
                    // nothing — only the first lets the walk go on up.
                    if (std.Io.Dir.cwd().statFile(io, candidate, .{ .follow_symlinks = false })) |_| {
                        log.debug("{s}:{d} :: dangling link inside a root [{s}]", .{ @src().file, @src().line, candidate });
                        return mod.StorageError.InvalidUrl;
                    } else |_| {}
                    candidate = std.Io.Dir.path.dirname(candidate) orelse return;
                    continue;
                },
                else => return Self.mapError(err),
            };
            defer self.allocator.free(real);
            if (std.mem.eql(u8, real, real_root) or Self.isInside(real_root, real)) {
                return;
            }
            log.debug("{s}:{d} :: links lead out of the root [{s}] [{s}]", .{ @src().file, @src().line, root, real });
            return mod.StorageError.InvalidUrl;
        }
    }

    /// Reports whether a real path sits strictly beneath a real root.
    ///
    /// A prefix test alone would put `/rootling` beneath `/root`, so the byte after
    /// the prefix must be a separator — or the root must itself end in one, as `/`
    /// does.
    ///
    /// - `real_root`: The root's real path.
    /// - `real`: The real path to place.
    /// - Returns: Whether `real` is beneath `real_root`.
    fn isInside(real_root: []const u8, real: []const u8) bool {
        if (!std.mem.startsWith(u8, real, real_root) or real.len == real_root.len) {
            return false;
        }
        if (real_root.len > 0 and std.Io.Dir.path.isSep(real_root[real_root.len - 1])) {
            return true;
        }
        return std.Io.Dir.path.isSep(real[real_root.len]);
    }

    /// Reports whether a directory entry is a session's temp file.
    ///
    /// Such a file is staging, not an asset: it appears for as long as a session is
    /// open, or for good after a crash, and listing it would show half a write.
    ///
    /// - `name`: The entry's name, without its directory.
    /// - Returns: Whether it is named as a temp file.
    pub fn isTempName(name: []const u8) bool {
        return std.mem.startsWith(u8, name, Self.temp_prefix) and std.mem.endsWith(u8, name, Self.temp_suffix);
    }

    /// Reports whether a directory entry is a lock file (`openExclusive`).
    ///
    /// Exactly the shape `lockPath` writes, so an asset of the caller's that
    /// merely shares the prefix and suffix (`.zigstorage-backup.lock`) still
    /// lists as one.
    ///
    /// - `name`: The entry's name, without its directory.
    /// - Returns: Whether it is named as a lock file.
    pub fn isLockName(name: []const u8) bool {
        const hex_length = 2 * Self.lock_hash_bytes;
        if (name.len != Self.temp_prefix.len + hex_length + Self.lock_suffix.len) {
            return false;
        }
        if (!std.mem.startsWith(u8, name, Self.temp_prefix) or !std.mem.endsWith(u8, name, Self.lock_suffix)) {
            return false;
        }
        for (name[Self.temp_prefix.len..][0..hex_length]) |digit| {
            if (!std.ascii.isHex(digit)) {
                return false;
            }
        }
        return true;
    }

    /// Reports whether a directory entry is a sidecar: a file the library keeps
    /// beside an asset, for it — a session's temp file (`isTempName`) or an
    /// exclusive session's lock file (`isLockName`). Never an asset, so `list`
    /// and `enumerate` skip it.
    ///
    /// - `name`: The entry's name, without its directory.
    /// - Returns: Whether it is named as a sidecar.
    pub fn isSidecarName(name: []const u8) bool {
        return Self.isTempName(name) or Self.isLockName(name);
    }

    /// Reports whether a path names a directory, following links.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `path`: The path to stat.
    /// - Returns: Whether a directory is there; false when nothing is.
    pub fn isDirectoryPath(io: std.Io, path: []const u8) bool {
        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
        return stat.kind == .directory;
    }

    /// Snapshots the immediate children of the addressed directory.
    ///
    /// Each child is addressed beneath this node's own URL, a directory with a
    /// trailing separator. Fails with `NotFound` when the directory is absent and
    /// `NotADirectory` when a file occupies the address.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory whose children are listed.
    /// - Returns: An open listing; the caller must close it.
    pub fn list(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!mod.NodeIterator {
        return self.listChildren(io, node, node.urlString());
    }

    /// Removes the directory's temp files unmodified for more than `older_than`.
    ///
    /// A temp is a session's staged file or a link `createLink` left before
    /// renaming it; a link goes as the entry it is, never followed. Names are
    /// collected first and deleted after, so the directory isn't changed under
    /// its own iteration. A temp file that goes before it is reached is
    /// skipped, not an error.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory to sweep.
    /// - `older_than`: How long a temp file must have gone unmodified.
    /// - Returns: How many were removed.
    pub fn removeTemps(self: *Self, io: std.Io, node: *mod.Node, older_than: std.Io.Duration) mod.StorageError!usize {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
        const path = try self.absolutePath(io, node);
        defer self.allocator.free(path);

        var dir = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch |err| {
            return Self.mapError(err);
        };
        defer dir.close(io);

        var names: std.ArrayList([]const u8) = .empty;
        defer {
            for (names.items) |name| {
                self.allocator.free(name);
            }
            names.deinit(self.allocator);
        }
        var entries = dir.iterate();
        while (true) {
            const entry = (entries.next(io) catch |err| return Self.mapError(err)) orelse break;
            // A filesystem that reports no kind is stat'd below, like any other entry.
            if (!Self.isTempKind(entry.kind) and entry.kind != .unknown) {
                continue;
            }
            if (!Self.isTempName(entry.name)) {
                continue;
            }
            const name = try self.allocator.dupe(u8, entry.name);
            errdefer self.allocator.free(name);
            try names.append(self.allocator, name);
        }

        const now = std.Io.Timestamp.now(io, .real);
        var removed: usize = 0;
        for (names.items) |name| {
            // `Dir.statFile` goes through libc's `fstatat` where `statx` is missing.
            const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch continue;
            if (!Self.isTempKind(stat.kind)) {
                continue;
            }
            if (stat.mtime.durationTo(now).nanoseconds < older_than.nanoseconds) {
                continue;
            }
            dir.deleteFile(io, name) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return Self.mapError(err),
            };
            removed += 1;
        }
        return removed;
    }

    /// Snapshots the immediate children of the directory `node` resolves to,
    /// addressing each beneath `base_url`.
    ///
    /// Public because `container://` and `bundle://` resolve to a `file://` node but
    /// must hand back addresses in their own scheme — the same terms on which
    /// `mapError` and `isConfined` are shared. Deriving the children from the address
    /// rather than the path is also what keeps a rooted backend's listing beneath its
    /// root instead of spelling the real path.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The `file://` directory whose children are read.
    /// - `base_url`: The canonical address each child's URL is built beneath.
    /// - Returns: An open listing; the caller must close it.
    pub fn listChildren(self: *Self, io: std.Io, node: *mod.Node, base_url: []const u8) mod.StorageError!mod.NodeIterator {
        const path = try self.absolutePath(io, node);
        defer self.allocator.free(path);

        var dir = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch |err| {
            return Self.mapError(err);
        };
        defer dir.close(io);

        var urls: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (urls.items) |url| {
                self.allocator.free(url);
            }
            urls.deinit(self.allocator);
        }

        var entries = dir.iterate();
        while (true) {
            const entry = (entries.next(io) catch |err| return Self.mapError(err)) orelse break;
            if (Self.isSidecarName(entry.name)) {
                continue;
            }
            const is_directory = switch (entry.kind) {
                .directory => true,
                // Resolved through, so a link to a directory lists as the directory
                // it reaches and a node built from it can be listed in turn.
                .sym_link, .unknown => Self.entryIsDirectory(io, dir, entry.name),
                else => false,
            };
            const url = try mod.NodeUrl.childUrl(self.allocator, base_url, entry.name, is_directory);
            errdefer self.allocator.free(url);
            try urls.append(self.allocator, url);
        }

        return mod.NodeIterator{ .snapshot = .{
            .allocator = self.allocator,
            .urls = try urls.toOwnedSlice(self.allocator),
        } };
    }

    /// Reports whether a relative address stays inside a root.
    ///
    /// **The containment rule every rooted scheme shares.** `container://` and any
    /// confined `file://` both join a caller-supplied path onto a directory, and
    /// joining alone confines nothing: the path is not normalised on the way in, so
    /// a `..` segment survives canonicalisation and the join hands the operating
    /// system a way back out of the subtree. Percent-encoding does not hide it
    /// either — `%2e%2e` is decoded before this sees it.
    ///
    /// Public because the container backend enforces the same rule over its own
    /// derived directory, on the same terms as `mapError`.
    ///
    /// The root itself is not a parameter: what makes a relative address escape is
    /// a property of the address, so the same check serves every root.
    ///
    /// - `path`: The node's decoded path, relative to the root it is joined onto.
    /// - Returns: Whether the path stays inside.
    pub fn isConfined(path: []const u8) bool {
        return Self.isConfinedOn(path, mod.Platform.is_windows);
    }

    /// `isConfined` for a chosen platform, so the Windows rules are testable on any.
    ///
    /// - `path`: The decoded path, without its leading slash.
    /// - `windows`: Whether `\` separates segments and `:` names a drive.
    /// - Returns: Whether the path stays beneath whatever it is joined onto.
    fn isConfinedOn(path: []const u8, windows: bool) bool {
        // An absolute path is not relative to anything, and a `..` segment is the
        // whole of how a relative one climbs out. Both are refused; a `.` segment
        // is harmless but pointless, and is left alone. On Windows a `\` is a
        // separator too — `%5C` decodes into one — so `..\..\x` is three segments
        // there, not one name.
        const separators: []const u8 = if (windows) "/\\" else "/";
        if (path.len > 0 and std.mem.findScalar(u8, separators, path[0]) != null) {
            return false;
        }
        if (windows and std.mem.findScalar(u8, path, ':') != null) {
            return false;
        }

        var walk = std.mem.splitAny(u8, path, separators);
        while (walk.next()) |segment| {
            if (std.mem.eql(u8, segment, "..")) {
                return false;
            }
        }
        return true;
    }

    /// Reads `key` from `environ`, treating an empty value as absent.
    ///
    /// Public for the same reason `mapError` and `isConfined` are: each `Platform`
    /// spells its container directory from the environment and would otherwise carry
    /// a copy of this, which is how two readings of "unset" drift apart. An
    /// empty value counts as absent because an exported-but-empty `HOME` names no
    /// directory.
    ///
    /// - `allocator`: Allocator the returned copy is drawn from.
    /// - `environ`: The environment to read.
    /// - `key`: The variable to read.
    /// - Returns: The value, owned by the caller, or null when it is unset or empty.
    pub fn environmentValue(allocator: std.mem.Allocator, environ: std.process.Environ, key: []const u8) ?[]const u8 {
        const value = environ.getAlloc(allocator, key) catch return null;
        if (value.len == 0) {
            allocator.free(value);
            return null;
        }
        return value;
    }

    /// Translates a native failure into the closest storage error.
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
            // Only `move` can raise this, and it handles the case itself; mapping
            // it here keeps it from reading as an unclassified failure if another
            // path ever reaches it.
            error.CrossDevice => mod.StorageError.Unsupported,
            // A filesystem that keeps no file locks (some NFS and FUSE mounts) has
            // no exclusive session, as a scheme without one does not.
            error.FileLocksUnsupported => mod.StorageError.Unsupported,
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

    /// Opens for reading, rejecting directories and mapping absence to `NotFound`.
    ///
    /// The one place a read-shaped operation turns a platform error into the
    /// library's, so `read` and `streamTo` cannot classify the same failure
    /// differently.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset being opened.
    /// - `path`: The resolved filesystem path.
    /// - Returns: An open file; the caller must close it. `Unsupported` for a named
    ///   pipe, which holds no bytes to read by position.
    fn openRead(io: std.Io, node: *mod.Node, path: []const u8) mod.StorageError!std.Io.File {
        if (node.isDirectory()) {
            return mod.StorageError.NotADirectory;
        }
        // Examined before the open: opening a FIFO blocks until a writer appears.
        const stat = try Self.statPath(io, path) orelse return mod.StorageError.NotFound;
        if (stat.kind == .named_pipe) {
            log.debug("{s}:{d} :: not storage, a named pipe [{s}]", .{ @src().file, @src().line, path });
            return mod.StorageError.Unsupported;
        }
        return std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_only }) catch |err| {
            return Self.mapError(err);
        };
    }

    /// Opens an existing regular file for in-place mutation.
    ///
    /// Never creates: an in-place mutation edits what is already stored, and
    /// creating here would silently turn a mistaken address into a new file.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset being opened.
    /// - Returns: An open file; the caller must close it.
    fn openMutable(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!std.Io.File {
        if (node.isDirectory()) {
            return mod.StorageError.NotADirectory;
        }

        const path = try self.absolutePath(io, node);
        defer self.allocator.free(path);

        return std.Io.Dir.openFileAbsolute(io, path, .{ .mode = .read_write }) catch |err| {
            return Self.mapError(err);
        };
    }

    /// Pushes a file's contents to the storage medium.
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

    /// Stats a path, or null when nothing is there.
    ///
    /// Absence is an answer rather than an error, so the callers that ask "is
    /// anything there" need no error handling at all. Links are followed.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `path`: The filesystem path to stat.
    /// - Returns: The file's metadata, or null when nothing is there.
    fn statPath(io: std.Io, path: []const u8) mod.StorageError!?std.Io.File.Stat {
        // Stat by path rather than through an open: opening a FIFO blocks until a
        // writer appears, and opening a mode-000 file fails — so `exists` would hang
        // on the one and report `Permission` for the other, where a stat needs no
        // access to the file at all.
        return std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => null,
            else => Self.mapError(err),
        };
    }

    /// Reports whether a directory entry resolves to a directory, following links.
    ///
    /// A link that cannot be followed — dangling, or unreadable — answers false, so
    /// it lists as an asset rather than failing the whole listing.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `dir`: The directory holding the entry.
    /// - `name`: The entry's name within `dir`.
    /// - Returns: Whether the entry resolves to a directory.
    fn entryIsDirectory(io: std.Io, dir: std.Io.Dir, name: []const u8) bool {
        const stat = dir.statFile(io, name, .{}) catch return false;
        return stat.kind == .directory;
    }

    /// Drops trailing separators from a filesystem path, keeping a bare root.
    ///
    /// A directory address carries its trailing slash into the resolved path, which
    /// the directory-creating calls need not see.
    ///
    /// - `path`: The resolved filesystem path.
    /// - Returns: The path without trailing separators, borrowed from `path`.
    fn withoutTrailingSeparator(path: []const u8) []const u8 {
        const trimmed = std.mem.trimEnd(u8, path, "/");
        if (trimmed.len == 0) {
            return path[0..@min(path.len, 1)];
        }
        return trimmed;
    }

    /// Creates the parent directory chain for `path`.
    ///
    /// Storing an asset should not require the caller to build the tree above it
    /// first, which is what every other backend already implies.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `path`: Path whose parent directories are created.
    fn ensureParent(io: std.Io, path: []const u8) mod.StorageError!void {
        const parent = std.Io.Dir.path.dirname(path) orelse return;
        // `createDirPath` examines a component that already exists without
        // following links, so a parent that is a link to a directory — macOS's
        // `/tmp` — would read as `NotDir`. A parent that resolves to a directory
        // needs nothing; a dangling link or a link to an asset still falls
        // through and is refused there.
        if (std.Io.Dir.cwd().statFile(io, parent, .{})) |stat| {
            if (stat.kind == .directory) {
                return;
            }
        } else |_| {}
        std.Io.Dir.cwd().createDirPath(io, parent) catch |err| {
            log.debug("{s}:{d} :: cannot create parent [{s}] [{t}]", .{
                @src().file, @src().line, parent, err,
            });
            return Self.mapError(err);
        };
    }

    /// Reports what an address names *within* the home directory, or null when it
    /// does not name one at all.
    ///
    /// **The marker is the authority, never the path.** `file://~/notes.txt` names a
    /// home; `file:///~/notes.txt` is the absolute path `/~/notes.txt`, a directory
    /// that happens to be called `~`, and stays one. A schemeless `~/notes.txt` is
    /// spelled into the first form when its address is built, so what a person types
    /// reaches a home and what an explicit URL spells reaches exactly what it says.
    ///
    /// Reading the authority is the one place this backend consults a component
    /// other than the path. It is what keeps home *resolution* here: the URL layer
    /// decides only where the marker goes, never what it means.
    ///
    /// - `node`: The address to read.
    /// - Returns: The path beneath the home directory, borrowed from `node`, or null
    ///   when the address names no home. An empty result is the home itself.
    fn homeRelative(node: *mod.Node) ?[]const u8 {
        if (!std.mem.eql(u8, node.host(), "~")) {
            return null;
        }
        return node.path();
    }

    /// Resolves a path beneath the home directory into a filesystem path.
    ///
    /// The expansion is a resolution step, not a canonicalisation one: `node.url`
    /// keeps the tilde it was written with, so an address stays portable between
    /// machines and users, and only the path this returns names one home in
    /// particular.
    ///
    /// - `rest`: The path beneath the home directory; empty for the home itself.
    /// - Returns: The filesystem path, owned by the caller.
    fn expandHome(self: *Self, rest: []const u8) mod.StorageError![]const u8 {
        const home = self.homeDirectory() orelse {
            log.debug("{s}:{d} :: no home directory in the environment", .{ @src().file, @src().line });
            return mod.StorageError.InvalidUrl;
        };
        defer self.allocator.free(home);

        // A home that ends in a separator would otherwise double it on the join.
        const base = std.mem.trimEnd(u8, home, "/\\");
        if (rest.len == 0) {
            return self.allocator.dupe(u8, base);
        }
        return self.allocator.print("{s}/{s}", .{ base, rest });
    }

    /// Reads the home directory from the environment, by `Home`'s rule.
    ///
    /// - Returns: The home directory, owned by the caller, or null when the
    ///   environment names none or it cannot be read.
    fn homeDirectory(self: *Self) ?[]const u8 {
        return mod.Home.alloc(self.allocator, self.environ) catch null;
    }

    /// Reports whether two backends are confined to the same subtree.
    ///
    /// A move resolves both addresses through one backend, which is sound only when
    /// the two agree on what they are rooted at. Two different roots would mean an
    /// address confined to one being joined onto the other — an escape by
    /// construction rather than by a `..` segment.
    ///
    /// - `left`: One backend's root, or null when it is unconfined.
    /// - `right`: The other backend's root, or null when it is unconfined.
    /// - Returns: Whether both address the same subtree.
    fn sameRoot(left: ?[]const u8, right: ?[]const u8) bool {
        if (left == null and right == null) {
            return true;
        }
        const one = left orelse return false;
        const other = right orelse return false;
        return std.mem.eql(u8, one, other);
    }

    /// Decides where a move lands, applying `mv`'s rule.
    ///
    /// A destination that stats as a directory takes the source inside it under its
    /// own name; anything else — absent, or an existing file — is the target itself.
    /// The stat is what makes this state-decided rather than spelling-decided, and
    /// the window between it and the rename is why the choice cannot be guaranteed
    /// from the addresses.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset being moved, whose name is what nests.
    /// - `dest`: The destination address as the caller spelled it.
    /// - `source_is_directory`: Whether the source is a directory on the medium,
    ///   which the caller already knows from its stat and which decides the trailing
    ///   slash on a nested address.
    /// - Returns: The resolved target, owned by the caller.
    fn resolveTarget(self: *Self, io: std.Io, node: *mod.Node, dest: *mod.Node, source_is_directory: bool) mod.StorageError!ResolvedTarget {
        // Resolved through this backend rather than the destination's own, which the
        // matching-root check in `move` is what makes correct — and it is what puts
        // the escape check on the destination as well as the source.
        const dest_path = try self.absolutePath(io, dest);
        defer self.allocator.free(dest_path);

        const existing = try Self.statPath(io, dest_path);
        const nests = if (existing) |stat| stat.kind == .directory else false;

        if (!nests) {
            const url = self.allocator.dupe(u8, dest.urlString()) catch {
                return mod.StorageError.OutOfMemory;
            };
            errdefer self.allocator.free(url);
            const path = self.allocator.dupe(u8, dest_path) catch {
                return mod.StorageError.OutOfMemory;
            };
            return ResolvedTarget{ .url = url, .path = path };
        }

        // The source's own name is what it keeps on the way in, which is the whole
        // of what nesting means. `childUrl` refuses an address that has no name.
        const name = std.Io.Dir.path.basenamePosix(node.path());
        const url = try mod.NodeUrl.childUrl(self.allocator, dest.urlString(), name, source_is_directory);
        errdefer self.allocator.free(url);
        const path = self.allocator.print("{s}/{s}", .{
            std.mem.trimEnd(u8, dest_path, "/"), name,
        }) catch return mod.StorageError.OutOfMemory;
        return ResolvedTarget{ .url = url, .path = path };
    }

    /// Fails unless the path's parent directory already exists.
    ///
    /// `mv` refuses to move into a directory that is not there rather than building
    /// it, and so does this — creating the tree would be a directory operation
    /// arriving through the back door of one that never asked for it.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `path`: The path whose parent must exist.
    fn requireParent(io: std.Io, path: []const u8) mod.StorageError!void {
        const parent = std.Io.Dir.path.dirname(path) orelse return;
        const stat = try Self.statPath(io, parent) orelse {
            log.debug("{s}:{d} :: destination parent absent [{s}]", .{ @src().file, @src().line, parent });
            return mod.StorageError.NotFound;
        };
        if (stat.kind != .directory) {
            return mod.StorageError.NotADirectory;
        }
    }

    /// Moves an asset whose two paths sit on different filesystems.
    ///
    /// `rename(2)` relinks an inode, and an inode number means nothing outside its
    /// own filesystem, so the only way across is to copy the bytes. Staged into a
    /// sibling temp file and committed by renaming, exactly as a session is, so the
    /// destination is never half-written — but the source is unlinked afterwards,
    /// which makes the pair non-atomic in a way a same-device move is not. A failure
    /// between the two leaves the asset at both addresses rather than at neither,
    /// which is the safe direction.
    ///
    /// One page at a time, so an asset larger than memory still moves. The mode is
    /// carried across, because a rename would have carried it with the inode and a
    /// program that loses its execute bit in transit is broken rather than merely
    /// re-stamped. The timestamps are not: a copy genuinely writes new bytes.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `source_path`: The asset to move.
    /// - `target_path`: Where it lands.
    fn copyAcrossDevices(self: *Self, io: std.Io, source_path: []const u8, target_path: []const u8) mod.StorageError!void {
        var source = std.Io.Dir.openFileAbsolute(io, source_path, .{ .mode = .read_only }) catch |err| {
            return Self.mapError(err);
        };
        defer source.close(io);

        // Read from the open handle rather than the path, so the mode carried over is
        // the one belonging to the bytes being copied.
        const info = source.stat(io) catch |err| return Self.mapError(err);

        const temp = try self.temporaryPath(io, target_path);
        defer self.allocator.free(temp);

        // Created with the source's own permissions rather than the default, so the
        // copy is never briefly more readable than what it holds. `umask` can only
        // reduce this, which is why the exact mode is still set below.
        const staged = std.Io.Dir.createFileAbsolute(io, temp, .{
            .exclusive = true,
            .permissions = info.permissions,
        }) catch |err| {
            return Self.mapError(err);
        };

        {
            // Scoped so the copy's failures release the temp file while `commit`,
            // which closes it itself, owns it afterwards.
            errdefer {
                staged.close(io);
                Self.discardTemp(io, temp);
            }

            var buffer: [Self.stream_chunk]u8 = undefined;
            var offset: u64 = 0;
            while (true) {
                const count = source.readPositionalAll(io, &buffer, offset) catch |err| {
                    return Self.mapError(err);
                };
                if (count == 0) {
                    break;
                }
                staged.writePositionalAll(io, buffer[0..count], offset) catch |err| {
                    return Self.mapError(err);
                };
                offset += count;
            }

            // A rename carries the mode with the inode; a copy would otherwise leave
            // the destination with whatever the umask gives, silently stripping the
            // execute bit off a program. Set before the commit, so a failure here
            // discards the temp file and leaves the source untouched rather than
            // publishing something with the wrong permissions.
            staged.setPermissions(io, info.permissions) catch |err| return Self.mapError(err);
        }

        Self.commit(io, .{
            .temp_path = temp,
            .dest_path = target_path,
            .file = staged,
            .io = io,
        }) catch |err| {
            Self.discardTemp(io, temp);
            return err;
        };

        // Only once the destination is committed, so the failure that leaves two
        // copies is preferred to the one that leaves none.
        std.Io.Dir.deleteFileAbsolute(io, source_path) catch |err| return Self.mapError(err);
    }

    /// Sets the moved asset's modification time to now, best effort.
    ///
    /// A move is a mutation, and `file://` synthesises its etag from size and mtime
    /// — so without this a same-device move would leave the etag identical and a
    /// caller watching for change would miss it. Deliberately unlike `mv`, which
    /// preserves the timestamp.
    ///
    /// Cannot fail the move: the asset is already at the destination, so reporting
    /// an error here would say the move failed when it did not, and a retry would
    /// move something that has already moved.
    ///
    /// A directory is touched itself and never recursively: its own mtime genuinely
    /// changed, because it was relinked, while nothing beneath it moved relative to
    /// it and claiming otherwise would be a lie about every entry.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `path`: The path that moved.
    fn touch(io: std.Io, path: []const u8) void {
        mod.Platform.touch(io, path);
    }

    /// Takes the session lock, mapping cancellation onto the storage error set.
    ///
    /// Serialises a node's session so two operations cannot race its staged state
    /// — losing a length update, or closing a temp file another is still writing
    /// to.
    ///
    /// - `io`: I/O implementation the operation runs under.
    fn lockExclusive(self: *Self, io: std.Io) mod.StorageError!void {
        self.lock.lock(io) catch return mod.StorageError.Cancelled;
    }

    /// Makes a staged replacement durable and swaps it in, closing the staged file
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

        // The rename is the commit point. POSIX replaces atomically, and so does
        // Windows on NTFS; on FAT32 or exFAT it replaces with no such promise.
        mod.Platform.replace(io, staged.temp_path, staged.dest_path) catch |err| {
            return Self.mapError(err);
        };
    }

    /// Removes a temp file, or `createLink`'s temp link, that will never be committed.
    ///
    /// The staged file must already be closed, because Windows refuses to delete a
    /// file that is still open. Cannot fail: a temp file that will not go away is
    /// logged and left behind rather than turned into an error on a path that is
    /// already abandoning the write.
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

    /// Ends any open session, discarding whatever it staged.
    ///
    /// The destination is left exactly as it was — nothing here can publish a staged
    /// replacement. Does nothing when no session is open, so it is safe on an
    /// unwinding path. Must be called with the session lock held, or from `deinit`
    /// where there is nothing left to contend with.
    fn discard(self: *Self) void {
        const staged = self.staged orelse return;
        self.staged = null;
        // Closed before the unlink, because Windows refuses to delete a file that
        // is still open. `save` orders its failure path the same way.
        staged.file.close(staged.io);
        Self.discardTemp(staged.io, staged.temp_path);
        if (staged.exclusive) |held| {
            held.close(staged.io);
        }
        self.allocator.free(staged.temp_path);
        self.allocator.free(staged.dest_path);
    }

    /// Reports whether an entry of this kind can be a temp left behind: a
    /// session's staged file, or the link `createLink` makes before renaming it.
    ///
    /// - `kind`: The entry's kind, not following links.
    /// - Returns: Whether `removeTemps` may sweep it.
    fn isTempKind(kind: std.Io.File.Kind) bool {
        return kind == .file or kind == .sym_link;
    }

    /// Builds a sibling path for a session's temp file.
    ///
    /// A sibling rather than a path in a temp directory, so the commit's rename never
    /// crosses a filesystem boundary. The name is unpredictable to anyone but this
    /// process, which is what stops whoever can write to that directory from
    /// pre-creating it as a symlink the staging open would follow. Fails only when the
    /// path cannot be allocated.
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
        // A fixed-length name beside the destination rather than its own name plus
        // a suffix: the suffix pushed any name over about 210 bytes past the
        // filesystem's limit, and a session on it failed `Permanent`.
        const directory = std.Io.Dir.path.dirname(path) orelse ".";
        return self.allocator.print("{s}{c}{s}{x}-{d}{s}", .{
            directory, std.Io.Dir.path.sep, Self.temp_prefix, std.mem.readInt(u64, &seed, .little), ticket, Self.temp_suffix,
        });
    }

    /// Gives the permissions a file `node` creates is made with, from its
    /// `create_mode`.
    ///
    /// - `node`: The node creating the file.
    /// - Returns: The permissions, or null for the platform default.
    fn createPermissions(node: *const mod.Node) ?std.Io.File.Permissions {
        const mode = node.create_mode orelse return null;
        return mod.Platform.filePermissions(mode);
    }

    /// Gives the permissions a session's temp file for the asset at `path` is
    /// made with: the asset's own where it exists, so the staged copy is never
    /// wider than the asset, else the node's `create_mode`.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The node staging the replacement.
    /// - `path`: The asset's filesystem path.
    /// - Returns: The permissions, or null for the platform default.
    fn tempPermissions(io: std.Io, node: *const mod.Node, path: []const u8) mod.StorageError!?std.Io.File.Permissions {
        if (try Self.statPath(io, path)) |stat| {
            if (stat.kind == .file) {
                return stat.permissions;
            }
        }
        return Self.createPermissions(node);
    }

    /// Takes the lock of the asset at `path`, waiting while another holder has it,
    /// for `openExclusive`.
    ///
    /// The asset need not exist, and is not created. Its lock file is, with any
    /// missing parent, open only to those who may write the asset (`lockMode`).
    /// A lock file already there is set to that mode when its owner takes it,
    /// and keeps its own when another user does. One that is a link, or not a
    /// regular file, is refused with `Permission`.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to lock.
    /// - `path`: The asset's resolved filesystem path.
    /// - Returns: The lock, held until the file is closed.
    fn lockAsset(self: *Self, io: std.Io, node: *const mod.Node, path: []const u8) mod.StorageError!std.Io.File {
        log.debug("{s}:{d} :: {s}", .{ @src().file, @src().line, @src().fn_name });
        try Self.ensureParent(io, path);
        const lock_path = try self.lockPath(path);
        defer self.allocator.free(lock_path);
        // So that whoever may not write the asset cannot open its lock to hold it.
        const basis = try Self.lockBasis(io, node, path);
        // Unknown, the classes that may write are those the umask leaves a write
        // bit, which the create reports: write-only for them meanwhile, never read.
        const made_mode = if (basis) |mode| Self.lockMode(mode) else 0o622;

        // The name is predictable, so a link may already be planted there: a
        // create that followed one would make and lock a file wherever it led,
        // outside a root included, since the root check sees only the asset.
        var attempts: u8 = 0;
        while (attempts < Self.temp_attempts) : (attempts += 1) {
            // Made exclusively, which never follows a link; `umask` can only
            // narrow the create, and `fitLock` sets the exact mode once it is
            // held. Already there is the usual case.
            if (std.Io.Dir.createFileAbsolute(io, lock_path, .{
                .exclusive = true,
                .truncate = false,
                .permissions = mod.Platform.filePermissions(made_mode),
            })) |made| {
                made.close(io);
            } else |err| if (err != error.PathAlreadyExists) {
                return Self.mapError(err);
            }

            // Gone again since the create (a `removeTree`) leaves null: made again.
            if (try Self.openLock(io, lock_path)) |held| {
                Self.fitLock(io, held, basis, lock_path);
                return held;
            }
        }
        // Removed as often as it was made: the directory is being torn down.
        return mod.StorageError.Transient;
    }

    /// Gives the POSIX mode a lock file's mode is derived from: the asset's own
    /// where it exists, else the node's `create_mode`.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The node taking the lock.
    /// - `path`: The asset's filesystem path.
    /// - Returns: The mode, or null when neither is known: the platform default
    ///   decides, or the platform has no POSIX mode.
    fn lockBasis(io: std.Io, node: *const mod.Node, path: []const u8) mod.StorageError!?u32 {
        if (try Self.statPath(io, path)) |stat| {
            if (stat.kind == .file) {
                return mod.Platform.permissionMode(stat.permissions);
            }
        }
        return node.create_mode;
    }

    /// Gives the mode of a lock file for an asset of mode `asset`: read and write
    /// for its owner, and for each other class of user (group, others) that may
    /// write the asset, and nothing for the rest. A lock opened only for reading
    /// can still be held, so a reader who may not write the asset must not be
    /// able to open its lock and stop every writer.
    ///
    /// - `asset`: The asset's POSIX mode.
    /// - Returns: The lock file's POSIX mode.
    fn lockMode(asset: u32) u32 {
        var mode: u32 = 0o600;
        // The write bit of the group, then of others.
        for ([_]u5{ 3, 0 }) |shift| {
            if (asset & (@as(u32, 0o2) << shift) != 0) {
                mode |= @as(u32, 0o6) << shift;
            }
        }
        return mode;
    }

    /// Sets a held lock file to the mode `lockMode` gives for `basis`, or for
    /// its own mode when `basis` is null, which the umask decided when it was
    /// made. A lock file that is another user's, or on a platform with no POSIX
    /// mode, is left as it is: the lock is held either way.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `lock`: The held lock file.
    /// - `basis`: The mode to derive from, from `lockBasis`.
    /// - `lock_path`: The lock file's path, for the log.
    fn fitLock(io: std.Io, lock: std.Io.File, basis: ?u32, lock_path: []const u8) void {
        // Through the handle, never the path, so a link swapped in is not set.
        const stat = lock.stat(io) catch |err| {
            log.debug("{s}:{d} :: lock mode unread [{s}] [{t}]", .{ @src().file, @src().line, lock_path, err });
            return;
        };
        const current = mod.Platform.permissionMode(stat.permissions) orelse return;
        const wanted = Self.lockMode(basis orelse current);
        if (current == wanted) {
            return;
        }
        lock.setPermissions(io, mod.Platform.filePermissions(wanted)) catch |err| {
            log.debug("{s}:{d} :: lock mode kept [{s}] [{t}]", .{ @src().file, @src().line, lock_path, err });
        };
    }

    /// Opens a lock file that is there and takes its lock, waiting while another
    /// holder has it, without following a link.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `lock_path`: The lock file's path.
    /// - Returns: The lock, held until the file is closed, or null when nothing
    ///   is there any more.
    fn openLock(io: std.Io, lock_path: []const u8) mod.StorageError!?std.Io.File {
        // Examined without following a link before the open: opening a FIFO would
        // block until a reader appeared, and the open refuses only a link and a
        // directory.
        const stat = std.Io.Dir.cwd().statFile(io, lock_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return Self.mapError(err),
        };
        if (stat.kind != .file) {
            log.debug("{s}:{d} :: lock is not a regular file [{s}] [{t}]", .{ @src().file, @src().line, lock_path, stat.kind });
            return mod.StorageError.Permission;
        }
        // Read-only: a lock needs no more, and a lock file 2.5.0 made for a
        // read-only asset (`0o400`) could be opened no other way.
        return std.Io.Dir.openFileAbsolute(io, lock_path, .{
            .mode = .read_only,
            .allow_directory = false,
            .follow_symlinks = false,
            .lock = .exclusive,
        }) catch |err| switch (err) {
            // A link swapped in after the examination.
            error.SymLinkLoop => {
                log.debug("{s}:{d} :: lock is a link [{s}]", .{ @src().file, @src().line, lock_path });
                return mod.StorageError.Permission;
            },
            error.FileNotFound => null,
            else => Self.mapError(err),
        };
    }

    /// Names the lock file for the asset at `path`: beside it, named by a hash
    /// of its name, which every process derives alike.
    ///
    /// - `path`: The asset's filesystem path.
    /// - Returns: The lock file's path, owned by the caller.
    fn lockPath(self: *Self, path: []const u8) mod.StorageError![]const u8 {
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(std.Io.Dir.path.basename(path), &digest, .{});
        const directory = std.Io.Dir.path.dirname(path) orelse ".";
        return self.allocator.print("{s}{c}{s}{x}{s}", .{
            directory, std.Io.Dir.path.sep, Self.temp_prefix, digest[0..Self.lock_hash_bytes], Self.lock_suffix,
        });
    }

    /// Converts a `file://` address into the filesystem path it names.
    ///
    /// The single translation from address to path, so the platform difference in
    /// how a path is rooted is decided once rather than at each operation.
    ///
    /// - `io`: I/O implementation the confinement check runs under.
    /// - `node`: The `file://` address to convert.
    /// - Returns: The filesystem path, owned by the caller.
    fn absolutePath(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError![]const u8 {
        return self.resolvePath(io, node, true);
    }

    /// Converts a `file://` address into a path, for an operation acting on a link
    /// rather than through it.
    ///
    /// `absolutePath` for `remove` and `removeTree`, which unlink or refuse a link
    /// without following it — so a link leading out of a rooted backend can still be
    /// removed, while its parents are held to the root as always.
    ///
    /// - `io`: I/O implementation the confinement check runs under.
    /// - `node`: The `file://` address to convert.
    /// - Returns: The filesystem path, owned by the caller.
    fn absoluteLinkPath(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError![]const u8 {
        return self.resolvePath(io, node, false);
    }

    /// Converts a `file://` address into the filesystem path it names.
    ///
    /// - `io`: I/O implementation the confinement check runs under.
    /// - `node`: The `file://` address to convert.
    /// - `follows_leaf`: Whether the operation follows a link at the address itself.
    /// - Returns: The filesystem path, owned by the caller.
    fn resolvePath(self: *Self, io: std.Io, node: *mod.Node, follows_leaf: bool) mod.StorageError![]const u8 {
        const path = node.path();

        // Confined: the address names a place *inside* the root, so the two are
        // joined and the result has to still be inside it.
        if (try self.rootCopy(io)) |root| {
            defer self.allocator.free(root);
            // A home address resolves to somewhere absolute, which is an escape by
            // any other name — refused here rather than expanded, on the same terms
            // as a `..` segment. This is what keeps the feature from punching a hole
            // through every rooted scheme.
            if (Self.homeRelative(node) != null) {
                log.debug("{s}:{d} :: home address inside a root [{s}] [{s}]", .{
                    @src().file, @src().line, root, path,
                });
                return mod.StorageError.InvalidUrl;
            }
            if (!Self.isConfined(path)) {
                log.debug("{s}:{d} :: address escapes the root [{s}] [{s}]", .{
                    @src().file, @src().line, root, path,
                });
                return mod.StorageError.InvalidUrl;
            }
            const joined = self.allocator.print("{s}/{s}", .{ root, path }) catch {
                return mod.StorageError.OutOfMemory;
            };
            errdefer self.allocator.free(joined);
            // The spelling is beneath the root; a link inside it can still lead out.
            try self.requireBeneath(io, root, joined, follows_leaf);
            return joined;
        }

        // Unrooted, so a home address has somewhere to go. Only a leading `~` is a
        // home: one further along is an ordinary directory whose name happens to be
        // a tilde, exactly as a shell reads it.
        if (Self.homeRelative(node)) |rest| {
            return self.expandHome(rest);
        }

        // `Node.path` strips the leading separator; on POSIX the resource is
        // rooted, while a Windows URL already carries its drive letter — or names a
        // UNC server in its authority.
        return mod.Platform.filesystemPath(self.allocator, node.host(), path);
    }

    /// Converts an `Io.Timestamp` into Unix seconds.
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

test "a confined backend resolves beneath its root" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var directory = try mod.Scratch.init();
    defer directory.deinit();

    var backend = mod.FileBackend.initRooted(allocator, directory.base);
    defer backend.deinit();

    // The address names a place inside the root, so it is joined onto it rather
    // than addressing the filesystem directly.
    var node = try mod.Node.init(allocator, io, .{ .block = .empty }, "file:///notes.txt");
    defer node.deinit();

    try backend.open(io, &node);
    try backend.append(io, &node, "confined");
    try backend.save(io, &node);

    const bytes = try backend.read(io, &node, .all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("confined", bytes);
}

test "a confined backend refuses an address that climbs out" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var directory = try mod.Scratch.init();
    defer directory.deinit();

    var backend = mod.FileBackend.initRooted(allocator, directory.base);
    defer backend.deinit();

    // Every spelling of the climb, including the one the URL layer decodes into a
    // `..` that a check on the caller's text would never have seen.
    for ([_][]const u8{
        "file:///../outside.txt",
        "file:///a/../../outside.txt",
        "file:///%2e%2e/outside.txt",
    }) |text| {
        var node = try mod.Node.init(allocator, io, .{ .block = .empty }, text);
        defer node.deinit();
        try std.testing.expectError(mod.StorageError.InvalidUrl, backend.read(io, &node, .all));
        try std.testing.expectError(mod.StorageError.InvalidUrl, backend.open(io, &node));
        try std.testing.expectError(mod.StorageError.InvalidUrl, backend.remove(io, &node));
    }
}

test "an unrooted backend still addresses the filesystem directly" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var directory = try mod.Scratch.init();
    defer directory.deinit();

    var backend = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer backend.deinit();

    const url = try directory.url("plain.txt");
    defer allocator.free(url);
    var node = try mod.Node.init(allocator, io, .{ .block = .empty }, url);
    defer node.deinit();

    // Confinement is opt-in: without a root the absolute address is honoured, which
    // is what every existing caller depends on.
    try backend.open(io, &node);
    try backend.append(io, &node, "direct");
    try backend.save(io, &node);
    try std.testing.expect(try backend.exists(io, &node));
}

test "confinement survives being replaced" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var directory = try mod.Scratch.init();
    defer directory.deinit();

    var backend = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer backend.deinit();

    // Copied rather than borrowed, so a caller's buffer need not outlive the call.
    var scratch: [512]u8 = undefined;
    const copy = try std.fmt.bufPrint(&scratch, "{s}", .{directory.base});
    try backend.setRoot(io, copy);
    @memset(&scratch, 0);

    var node = try mod.Node.init(allocator, io, .{ .block = .empty }, "file:///kept.txt");
    defer node.deinit();
    try backend.open(io, &node);
    try backend.append(io, &node, "kept");
    try backend.save(io, &node);
    try std.testing.expect(try backend.exists(io, &node));
}

test "file backend passes the conformance suite" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer backend.deinit();

    const prefix = try temp.url("");
    defer allocator.free(prefix);

    try mod.BackendConformance.runAll(mod.FileBackend, &backend, allocator, io, prefix);
    var other = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer other.deinit();
    try mod.BackendConformance.runExclusive(mod.FileBackend, &backend, &other, allocator, io, prefix);
}

/// Reads the permission bits of `path` straight from the filesystem.
///
/// The library exposes no mode attribute, so the tests of `createDirectory` and
/// `setPermissions` observe what they did through `std` instead.
///
/// - `io`: I/O implementation the operation runs under.
/// - `path`: The filesystem path to stat.
/// - Returns: The path's permission bits.
fn modeOf(io: std.Io, path: []const u8) !u32 {
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    return @as(u32, stat.permissions.toMode()) & 0o7777;
}

test "file backend creates a directory tree with an exact leaf mode" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer backend.deinit();

    const url = try temp.url("one/two/three/");
    defer allocator.free(url);
    var node = try mod.Node.init(allocator, io, .{ .block = .empty }, url);
    defer node.deinit();

    // A mode the default umask would narrow, so passing proves it was set rather
    // than merely requested at creation.
    try backend.createDirectory(io, &node, 0o770);
    const leaf = try allocator.print("{s}/one/two/three", .{temp.base});
    defer allocator.free(leaf);
    try std.testing.expectEqual(@as(u32, 0o770), try modeOf(io, leaf));
    try std.testing.expect(try backend.exists(io, &node));

    // Already there is success, and the mode is still applied.
    try backend.createDirectory(io, &node, 0o700);
    try std.testing.expectEqual(@as(u32, 0o700), try modeOf(io, leaf));
    try backend.createDirectory(io, &node, null);
    try std.testing.expectEqual(@as(u32, 0o700), try modeOf(io, leaf));
}

test "file backend refuses a directory where an asset stands" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer backend.deinit();

    const file_url = try temp.url("occupied");
    defer allocator.free(file_url);
    var file = try mod.Node.init(allocator, io, .{ .block = .empty }, file_url);
    defer file.deinit();
    try backend.open(io, &file);
    try backend.save(io, &file);

    const leaf_url = try temp.url("occupied/");
    defer allocator.free(leaf_url);
    var leaf = try mod.Node.init(allocator, io, .{ .block = .empty }, leaf_url);
    defer leaf.deinit();
    try std.testing.expectError(mod.StorageError.NotADirectory, backend.createDirectory(io, &leaf, null));

    const nested_url = try temp.url("occupied/below/");
    defer allocator.free(nested_url);
    var nested = try mod.Node.init(allocator, io, .{ .block = .empty }, nested_url);
    defer nested.deinit();
    try std.testing.expectError(mod.StorageError.NotADirectory, backend.createDirectory(io, &nested, null));
}

test "file backend sets the mode of an asset and a directory" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer backend.deinit();

    const file_url = try temp.url("secret.txt");
    defer allocator.free(file_url);
    var file = try mod.Node.init(allocator, io, .{ .block = .empty }, file_url);
    defer file.deinit();
    try backend.open(io, &file);
    try backend.append(io, &file, "hidden");
    try backend.save(io, &file);

    try backend.setPermissions(io, &file, 0o600);
    const file_path = try allocator.print("{s}/secret.txt", .{temp.base});
    defer allocator.free(file_path);
    try std.testing.expectEqual(@as(u32, 0o600), try modeOf(io, file_path));

    const dir_url = try temp.url("");
    defer allocator.free(dir_url);
    var dir = try mod.Node.init(allocator, io, .{ .block = .empty }, dir_url);
    defer dir.deinit();
    try backend.setPermissions(io, &dir, 0o750);
    try std.testing.expectEqual(@as(u32, 0o750), try modeOf(io, temp.base));
    // Restored so the fixture's teardown is not at the mercy of the mode.
    try backend.setPermissions(io, &dir, 0o700);

    const missing_url = try temp.url("absent.txt");
    defer allocator.free(missing_url);
    var missing = try mod.Node.init(allocator, io, .{ .block = .empty }, missing_url);
    defer missing.deinit();
    try std.testing.expectError(mod.StorageError.NotFound, backend.setPermissions(io, &missing, 0o600));
}

test "file backend removes only stale temp files, one level deep" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    const stale = ".zigstorage-00000000000000aa-1.tmp";
    const fresh = ".zigstorage-00000000000000bb-2.tmp";
    for ([_][]const u8{ stale, fresh, "keep.txt", "keep.zigstorage-x.tmp" }) |name| {
        try temp.tmp.dir.writeFile(io, .{ .sub_path = name, .data = "x" });
    }
    try temp.tmp.dir.createDirPath(io, "sub");
    try temp.tmp.dir.writeFile(io, .{ .sub_path = "sub/" ++ stale, .data = "x" });
    const two_hours_ago = std.Io.Timestamp.now(io, .real).subDuration(.fromSeconds(2 * 3600));
    for ([_][]const u8{ stale, "sub/" ++ stale }) |name| {
        try temp.tmp.dir.setTimestamps(io, name, .{ .modify_timestamp = .{ .new = two_hours_ago } });
    }

    const dir_url = try temp.url("");
    defer allocator.free(dir_url);
    var dir = try mod.Node.init(allocator, io, .{ .block = .empty }, dir_url);
    defer dir.deinit();

    try std.testing.expectEqual(@as(usize, 1), try dir.removeTemps(.fromSeconds(3600)));
    try std.testing.expectError(error.FileNotFound, temp.tmp.dir.statFile(io, stale, .{}));
    _ = try temp.tmp.dir.statFile(io, fresh, .{});
    _ = try temp.tmp.dir.statFile(io, "keep.txt", .{});
    _ = try temp.tmp.dir.statFile(io, "keep.zigstorage-x.tmp", .{}); // not a temp name
    _ = try temp.tmp.dir.statFile(io, "sub/" ++ stale, .{}); // not recursive

    // Zero age takes the fresh one too.
    try std.testing.expectEqual(@as(usize, 1), try dir.removeTemps(.fromSeconds(0)));
    try std.testing.expectError(error.FileNotFound, temp.tmp.dir.statFile(io, fresh, .{}));
}

test "file backend removes a stale temp link without following it" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    // What `createLink` leaves when its process dies before the rename: a link
    // under a temp name, here to a file that must survive the sweep.
    const orphan = ".zigstorage-00000000000000cc-3.tmp";
    try temp.tmp.dir.writeFile(io, .{ .sub_path = "target.txt", .data = "x" });
    try temp.tmp.dir.symLink(io, "target.txt", orphan, .{});

    const dir_url = try temp.url("");
    defer allocator.free(dir_url);
    var dir = try mod.Node.init(allocator, io, .{ .block = .empty }, dir_url);
    defer dir.deinit();

    // Fresh, it stays; once old enough it goes, and only the link does.
    try std.testing.expectEqual(@as(usize, 0), try dir.removeTemps(.fromSeconds(3600)));
    try std.testing.expectEqual(@as(usize, 1), try dir.removeTemps(.fromSeconds(0)));
    try std.testing.expectError(error.FileNotFound, temp.tmp.dir.statFile(io, orphan, .{ .follow_symlinks = false }));
    _ = try temp.tmp.dir.statFile(io, "target.txt", .{});
}

test "file backend lists one level, marking directories" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer backend.deinit();

    for ([_][]const u8{ "top.txt", "sub/inner.txt" }) |name| {
        const url = try temp.url(name);
        defer allocator.free(url);
        var asset = try mod.Node.init(allocator, io, .{ .block = .empty }, url);
        defer asset.deinit();
        try backend.open(io, &asset);
        try backend.save(io, &asset);
    }
    const empty_url = try temp.url("empty/");
    defer allocator.free(empty_url);
    var empty = try mod.Node.init(allocator, io, .{ .block = .empty }, empty_url);
    defer empty.deinit();
    try backend.createDirectory(io, &empty, null);

    const dir_url = try temp.url("");
    defer allocator.free(dir_url);
    var dir = try mod.Node.init(allocator, io, .{ .block = .empty }, dir_url);
    defer dir.deinit();

    var listing = try backend.list(io, &dir);
    defer listing.close();

    var files: usize = 0;
    var directories: usize = 0;
    while (try listing.next()) |url| {
        var child = try mod.Node.init(allocator, io, .{ .block = .empty }, url);
        defer child.deinit();
        // Not recursive: the nested asset never appears.
        try std.testing.expect(std.mem.find(u8, url, "inner.txt") == null);
        if (child.isDirectory()) {
            directories += 1;
        } else {
            files += 1;
        }
    }
    try std.testing.expectEqual(1, files);
    try std.testing.expectEqual(2, directories);

    // A freshly created directory lists as empty rather than absent.
    var nothing = try backend.list(io, &empty);
    defer nothing.close();
    try std.testing.expectEqual(@as(?[]const u8, null), try nothing.next());
}

test "file backend removes a tree without following a link out of it" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer backend.deinit();

    // Something outside the tree, reachable from inside it only through a link.
    for ([_][]const u8{ "outside/keep.txt", "tree/own.txt", "tree/nested/deep.txt" }) |name| {
        const url = try temp.url(name);
        defer allocator.free(url);
        var asset = try mod.Node.init(allocator, io, .{ .block = .empty }, url);
        defer asset.deinit();
        try backend.open(io, &asset);
        try backend.save(io, &asset);
    }
    const outside = try allocator.print("{s}/outside", .{temp.base});
    defer allocator.free(outside);
    const inner_link = try allocator.print("{s}/tree/link", .{temp.base});
    defer allocator.free(inner_link);
    const outer_link = try allocator.print("{s}/alias", .{temp.base});
    defer allocator.free(outer_link);
    try std.Io.Dir.symLinkAbsolute(io, outside, inner_link, .{ .is_directory = true });
    try std.Io.Dir.symLinkAbsolute(io, outside, outer_link, .{ .is_directory = true });

    // An address naming a link is not a directory to empty, even though following it
    // would reach one.
    const alias_url = try temp.url("alias/");
    defer allocator.free(alias_url);
    var alias = try mod.Node.init(allocator, io, .{ .block = .empty }, alias_url);
    defer alias.deinit();
    try std.testing.expectError(mod.StorageError.NotADirectory, backend.removeTree(io, &alias));

    const tree_url = try temp.url("tree/");
    defer allocator.free(tree_url);
    var tree = try mod.Node.init(allocator, io, .{ .block = .empty }, tree_url);
    defer tree.deinit();
    try backend.removeTree(io, &tree);
    try std.testing.expect(!try backend.exists(io, &tree));

    // The link inside was unlinked, not descended: what it pointed at survives.
    const keep_url = try temp.url("outside/keep.txt");
    defer allocator.free(keep_url);
    var keep = try mod.Node.init(allocator, io, .{ .block = .empty }, keep_url);
    defer keep.deinit();
    try std.testing.expect(try backend.exists(io, &keep));
}

test "file backend refuses to remove a root" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    // Refused before anything resolves, so none of these can reach the disk.
    var unrooted = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer unrooted.deinit();
    var rooted = mod.FileBackend.initRooted(allocator, temp.base);
    defer rooted.deinit();
    for ([_][]const u8{ "file:///", "file://~", "file://~/" }) |text| {
        var node = try mod.Node.init(allocator, io, .{ .block = .empty }, text);
        defer node.deinit();
        try std.testing.expectError(mod.StorageError.InvalidUrl, unrooted.removeTree(io, &node));
        try std.testing.expectError(mod.StorageError.InvalidUrl, rooted.removeTree(io, &node));
    }

    // A rooted backend still refuses the climb out, on the usual terms.
    var escape = try mod.Node.init(allocator, io, .{ .block = .empty }, "file:///../elsewhere/");
    defer escape.deinit();
    try std.testing.expectError(mod.StorageError.InvalidUrl, rooted.removeTree(io, &escape));
}

test "file backend creates missing parent directories" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer backend.deinit();

    const url = try temp.url("deep/nested/tree/file.bin");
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

test "file backend stores beneath a parent that is a link to a directory" {
    if (@import("builtin").os.tag == .windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    const target = try allocator.print("{s}/target", .{temp.base});
    defer allocator.free(target);
    try std.Io.Dir.cwd().createDirPath(io, target);
    const link = try allocator.print("{s}/link", .{temp.base});
    defer allocator.free(link);
    try std.Io.Dir.symLinkAbsolute(io, target, link, .{ .is_directory = true });

    var backend = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer backend.deinit();

    var node = try temp.node("link/file.bin");
    defer node.deinit();

    try backend.open(io, &node);
    try backend.append(io, &node, "through the link");
    try backend.save(io, &node);

    var landed = try temp.node("target/file.bin");
    defer landed.deinit();
    const bytes = try backend.read(io, &landed, .all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("through the link", bytes);
}

test "file backend leaves no temp files behind after create" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer backend.deinit();

    const url = try temp.url("atomic.bin");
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

    var directory = try std.Io.Dir.openDirAbsolute(io, temp.base, .{ .iterate = true });
    defer directory.close(io);
    var walker = try directory.walk(allocator);
    defer walker.deinit();

    var seen: usize = 0;
    while (try walker.next(io)) |entry| {
        try std.testing.expect(std.mem.find(u8, entry.basename, ".tmp") == null);
        seen += 1;
    }
    try std.testing.expectEqual(1, seen);
}

test "file backend sync targets the asset, not a temp file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer backend.deinit();

    const url = try temp.url("target.bin");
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
    var directory = try std.Io.Dir.openDirAbsolute(io, temp.base, .{ .iterate = true });
    defer directory.close(io);
    var walker = try directory.walk(allocator);
    defer walker.deinit();

    var seen: usize = 0;
    while (try walker.next(io)) |entry| {
        try std.testing.expect(std.mem.find(u8, entry.basename, ".tmp") == null);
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

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer backend.deinit();

    const url = try temp.url("absent.bin");
    defer allocator.free(url);

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, url);
    defer node.deinit();

    try std.testing.expectError(mod.StorageError.NotFound, backend.save(io, &node));
}

test "file backend does not populate attributes on write" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer backend.deinit();

    const url = try temp.url("attrs.json");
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

/// Not in `std.c`.
extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "file backend refuses to read a named pipe rather than wait for a writer" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    const path = try std.Io.Dir.path.joinZ(allocator, &.{ scratch.base, "pipe" });
    defer allocator.free(path);
    try std.testing.expectEqual(0, mkfifo(path, 0o600));
    try scratch.tmp.dir.symLink(io, "pipe", "link", .{});
    // Held open for writing, so that a read that did open it would fail this test
    // rather than hang it.
    const held = try scratch.tmp.dir.openFile(io, "pipe", .{ .mode = .read_write });
    defer held.close(io);

    for ([_][]const u8{ "pipe", "link" }) |name| {
        var node = try scratch.node(name);
        defer node.deinit();
        try std.testing.expect(try node.exists());
        try std.testing.expectError(mod.StorageError.Unsupported, node.read(.all));
        var sink = std.Io.Writer.Allocating.init(allocator);
        defer sink.deinit();
        try std.testing.expectError(mod.StorageError.Unsupported, node.streamTo(&sink.writer, .all));
    }
}

test "file backend reads a file that reports size 0 to its end, bounded" {
    // /dev/zero reports size 0 and never ends, as procfs files report 0 and do.
    var zero = try mod.Node.initPath(std.testing.allocator, std.testing.io, .{ .block = .empty }, "/dev/zero");
    defer zero.deinit();
    const bounded = try zero.read(.{ .length = 10 });
    defer std.testing.allocator.free(bounded);
    const zeros: [10]u8 = @splat(0);
    try std.testing.expectEqualSlices(u8, &zeros, bounded);
    const capped = try zero.read(.all);
    defer std.testing.allocator.free(capped);
    try std.testing.expectEqual(FileBackend.unsized_limit, capped.len);

    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    try scratch.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "empty.txt", .data = "" });
    var empty = try scratch.node("empty.txt");
    defer empty.deinit();
    const nothing = try empty.read(.all);
    defer std.testing.allocator.free(nothing);
    try std.testing.expectEqual(@as(usize, 0), nothing.len);
}

test "file backend reads a slice without loading the whole file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer backend.deinit();

    const url = try temp.url("big.bin");
    defer allocator.free(url);

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, url);
    defer node.deinit();

    const payload = try allocator.alloc(u8, 200 * 1024);
    defer allocator.free(payload);
    for (payload, 0..) |*byte, index| {
        byte.* = @intCast(index % 251);
    }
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

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer backend.deinit();

    // `#` would otherwise open a fragment and `?` a query, truncating the address
    // at that byte — the walk has to escape them or it names the wrong file.
    const names = [_][]const u8{ "hash%23tag.json", "q%3Fuery.json", "with%20space.json", "plain.json" };
    for (names) |name| {
        const url = try temp.url(name);
        defer allocator.free(url);

        var node = try mod.Node.init(allocator, io, .{ .block = .empty }, url);
        defer node.deinit();
        try backend.open(io, &node);
        try backend.append(io, &node, name);
        try backend.save(io, &node);
    }

    const directory = try temp.url("");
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

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer backend.deinit();

    const url = try temp.url("stream.bin");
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

test "a move from a rooted backend keeps the root on the node it returns" {
    // A rooted backend resolves beneath its root, so the root never appears in the
    // URL — and a node built from that address alone would resolve it against the
    // whole filesystem. Without the confinement carrying over, the handle a move
    // hands back addresses somewhere its source could not.
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var source = try mod.Node.init(allocator, io, .{ .block = .empty }, "file:///from.bin");
    defer source.deinit();
    try source.backend.file.setRoot(io, temp.base);
    try source.open();
    try source.append("confined");
    try source.save();

    var dest = try mod.Node.init(allocator, io, .{ .block = .empty }, "file:///to.bin");
    defer dest.deinit();
    try dest.backend.file.setRoot(io, temp.base);

    var landed = try source.moveTo(&dest);
    defer landed.deinit();

    const bytes = try landed.read(.all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("confined", bytes);
}

test "the cross-device fallback copies the bytes and the mode, then drops the source" {
    // `EXDEV` needs a second mounted filesystem to provoke, which no unit test can
    // conjure — so the fallback is exercised directly. That covers everything the
    // suite otherwise cannot reach except the routing itself.
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    const source_path = try allocator.print("{s}/program.bin", .{temp.base});
    defer allocator.free(source_path);
    const target_path = try allocator.print("{s}/relocated.bin", .{temp.base});
    defer allocator.free(target_path);

    const payload = "across the boundary";
    {
        const file = try std.Io.Dir.createFileAbsolute(io, source_path, .{});
        defer file.close(io);
        try file.writePositionalAll(io, payload, 0);
        // Something other than what a fresh create would give, or the assertion
        // below could pass without the mode having been carried at all.
        try file.setPermissions(io, .executable_file);
    }
    const before = try mod.FileBackend.statPath(io, source_path) orelse return error.TestUnexpectedResult;

    var backend = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer backend.deinit();
    try backend.copyAcrossDevices(io, source_path, target_path);

    const after = try mod.FileBackend.statPath(io, target_path) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(before.permissions, after.permissions);
    try std.testing.expectEqual(payload.len, after.size);

    var landed = try mod.Node.init(allocator, io, .{ .block = .empty }, target_path);
    defer landed.deinit();
    const bytes = try landed.read(.all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings(payload, bytes);

    // The source goes only once the destination is committed, so a failure leaves
    // two copies rather than none — but a success leaves one.
    try std.testing.expect(try mod.FileBackend.statPath(io, source_path) == null);
}

/// A stand-in environment naming one home directory.
///
/// Built at runtime rather than from comptime entries, because the home under test
/// is a temp directory whose name is drawn when the test runs — which is what lets
/// these cases do real I/O against a real home without touching the developer's.
const HomeEnviron = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    /// The `HOME=...` entry, owned.
    entry: [:0]u8,
    /// The null-terminated entry list the environment reads.
    entries: [:null]?[*:0]const u8,

    /// Builds an environment whose only variable is `HOME`.
    ///
    /// Windows has no environment block to stand in for — `std.process.Environ`
    /// there can only name the real one — so a test built on this is skipped there.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `home`: The directory `HOME` names.
    /// - Returns: The initialised value; `SkipZigTest` on Windows.
    fn init(allocator: std.mem.Allocator, home: []const u8) !Self {
        if (comptime mod.Platform.is_windows) {
            return error.SkipZigTest;
        }
        const entry = try allocator.printSentinel("HOME={s}", .{home}, 0);
        errdefer allocator.free(entry);

        const entries = try allocator.allocSentinel(?[*:0]const u8, 1, null);
        entries[0] = entry.ptr;
        return Self{ .allocator = allocator, .entry = entry, .entries = entries };
    }

    /// Releases the entry list and the variable behind it.
    fn deinit(self: *Self) void {
        self.allocator.free(self.entries);
        self.allocator.free(self.entry);
    }

    /// Reports the environment these entries make up.
    ///
    /// - Returns: The stand-in environment.
    fn environ(self: *const Self) std.process.Environ {
        return if (comptime mod.Platform.is_windows) .empty else std.process.Environ{ .block = .{ .slice = self.entries } };
    }
};

test "a schemeless home address is spelled into the authority" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // What a person types has no scheme, so it is read as a `file://` address — and
    // the tilde is put where it can be told apart from a directory called `~`.
    var typed = try mod.Node.init(allocator, io, .{ .block = .empty }, "~/notes.txt");
    defer typed.deinit();
    try std.testing.expectEqualStrings("file://~/notes.txt", typed.urlString());
    try std.testing.expectEqualStrings("~", typed.host());
    try std.testing.expectEqualStrings("notes.txt", typed.path());

    var spelled = try mod.Node.init(allocator, io, .{ .block = .empty }, "file://~/notes.txt");
    defer spelled.deinit();
    try std.testing.expect(typed.eql(&spelled));
    try std.testing.expectEqual(typed.hash(), spelled.hash());
}

test "a home address resolves beneath the home directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var fake = try HomeEnviron.init(allocator, temp.base);
    defer fake.deinit();

    for ([_][]const u8{ "~/notes.txt", "file://~/notes.txt" }) |text| {
        var node = try mod.Node.init(allocator, io, fake.environ(), text);
        defer node.deinit();
        try node.open();
        try node.append("under the home");
        try node.save();

        // The address keeps its tilde; only the path behind it names one home.
        try std.testing.expectEqualStrings("file://~/notes.txt", node.urlString());

        const direct_url = try temp.url("notes.txt");
        defer allocator.free(direct_url);
        var direct = try mod.Node.init(allocator, io, .{ .block = .empty }, direct_url);
        defer direct.deinit();

        const bytes = try direct.read(.all);
        defer allocator.free(bytes);
        try std.testing.expectEqualStrings("under the home", bytes);
        try direct.remove();
    }
}

test "an absolute path spelling a tilde is a directory called one" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var fake = try HomeEnviron.init(allocator, temp.base);
    defer fake.deinit();

    // `file:///~/notes.txt` is the absolute path `/~/notes.txt`: the tilde is a path
    // component, not an authority, so it names a directory that happens to be called
    // `~`. Rooted here so the case can be written without touching the real root.
    var literal = try mod.Node.init(allocator, io, fake.environ(), "file:///~/notes.txt");
    defer literal.deinit();
    try literal.backend.file.setRoot(io, temp.base);
    try literal.open();
    try literal.append("not a home");
    try literal.save();

    var home = try mod.Node.init(allocator, io, fake.environ(), "~/notes.txt");
    defer home.deinit();
    try std.testing.expect(!literal.eql(&home));

    const direct_url = try temp.url("~/notes.txt");
    defer allocator.free(direct_url);
    var direct = try mod.Node.init(allocator, io, .{ .block = .empty }, direct_url);
    defer direct.deinit();

    const bytes = try direct.read(.all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("not a home", bytes);
}

test "the home itself is addressable" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var fake = try HomeEnviron.init(allocator, temp.base);
    defer fake.deinit();

    for ([_][]const u8{ "~", "file://~" }) |text| {
        var node = try mod.Node.init(allocator, io, fake.environ(), text);
        defer node.deinit();
        try std.testing.expect(try node.exists());
    }
}

test "only the leading tilde is a home marker" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var fake = try HomeEnviron.init(allocator, temp.base);
    defer fake.deinit();

    // The inner tilde is an ordinary directory that happens to be named one, exactly
    // as a shell reads it.
    var node = try mod.Node.init(allocator, io, fake.environ(), "~/docs/~/notes.txt");
    defer node.deinit();
    try node.open();
    try node.append("literal");
    try node.save();

    const direct_url = try temp.url("docs/~/notes.txt");
    defer allocator.free(direct_url);
    var direct = try mod.Node.init(allocator, io, .{ .block = .empty }, direct_url);
    defer direct.deinit();
    try std.testing.expect(try direct.exists());
}

test "a rooted backend refuses a home address" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var fake = try HomeEnviron.init(allocator, temp.base);
    defer fake.deinit();

    var node = try mod.Node.init(allocator, io, fake.environ(), "~/escape.txt");
    defer node.deinit();
    // Expanding here would resolve outside the very subtree the root exists to
    // confine, which is an escape by any other name.
    try node.backend.file.setRoot(io, temp.base);

    try std.testing.expectError(mod.StorageError.InvalidUrl, node.exists());
    try std.testing.expectError(mod.StorageError.InvalidUrl, node.read(.all));
    try std.testing.expectError(mod.StorageError.InvalidUrl, node.remove());
}

test "a home address without a home in the environment is refused" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var node = try mod.Node.init(allocator, io, .{ .block = .empty }, "~/notes.txt");
    defer node.deinit();

    // An environment naming no home cannot resolve the address, and saying so beats
    // resolving it to something else.
    try std.testing.expectError(mod.StorageError.InvalidUrl, node.exists());
}

test "available space is reported for a path and one not yet created" {
    if (comptime !mod.Platform.is_darwin) {
        return error.SkipZigTest;
    }
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();

    var node = try scratch.node("");
    defer node.deinit();
    try std.testing.expect((try node.availableSpace()).? > 0);

    // Not there yet: measured on its nearest existing ancestor's volume.
    var later = try scratch.node("not/yet/here/");
    defer later.deinit();
    try std.testing.expect((try later.availableSpace()).? > 0);
}

test "available space beneath an unreachable directory is refused, not measured above it" {
    if (comptime !mod.Platform.is_darwin) {
        return error.SkipZigTest;
    }
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    try scratch.tmp.dir.createDir(std.testing.io, "sealed", .default_dir);
    try scratch.tmp.dir.setFilePermissions(std.testing.io, "sealed", .fromMode(0o000), .{});
    defer scratch.tmp.dir.setFilePermissions(std.testing.io, "sealed", .fromMode(0o700), .{}) catch {};

    var node = try scratch.node("sealed/inside/");
    defer node.deinit();
    try std.testing.expectError(mod.StorageError.Permission, node.availableSpace());
}

test "file backend refuses to remove a tree named by a dot leaf" {
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    try scratch.tmp.dir.createDirPath(std.testing.io, "kept/child");

    // Each of these names a directory that holds `kept`, under a spelling the
    // empty-path guard cannot see. A regression would empty the scratch directory
    // rather than anything outside it. Spelled as URLs, which keep the dot segments
    // that `initPath` would collapse.
    var base: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer base.deinit();
    try mod.NodeUrl.writeFileUrl(&base.writer, scratch.base, true);
    for ([_][]const u8{ "kept/child/..", "kept/child/../", "kept/..", "kept/." }) |name| {
        const text = try std.mem.concat(std.testing.allocator, u8, &.{ base.written(), name });
        defer std.testing.allocator.free(text);
        var node = try mod.Node.init(std.testing.allocator, std.testing.io, .{ .block = .empty }, text);
        defer node.deinit();
        try std.testing.expectError(mod.StorageError.InvalidUrl, node.removeTree());
    }

    var rooted = mod.FileBackend.initRooted(std.testing.allocator, scratch.base);
    defer rooted.deinit();
    for ([_][]const u8{ "file:///.", "file:///./", "file:///kept/.." }) |text| {
        var node = try mod.Node.init(std.testing.allocator, std.testing.io, .{ .block = .empty }, text);
        defer node.deinit();
        try std.testing.expectError(mod.StorageError.InvalidUrl, rooted.removeTree(std.testing.io, &node));
    }

    const stat = try scratch.tmp.dir.statFile(std.testing.io, "kept/child", .{});
    try std.testing.expectEqual(std.Io.File.Kind.directory, stat.kind);
}

test "a session commit keeps the mode of the asset it replaces" {
    if (comptime mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();

    var node = try scratch.node("private.txt");
    defer node.deinit();
    var first: std.Io.Reader = .fixed("first");
    try node.streamFrom(&first);
    try node.setPermissions(0o600);

    try node.open();
    try node.append("second");
    // The staged copy is as private as what it replaces for the whole session.
    const staged = (try mod.FileBackend.statPath(std.testing.io, node.backend.file.staged.?.temp_path)).?;
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), staged.permissions.toMode() & 0o777);
    try node.save();

    const path = try scratch.path("private.txt");
    defer std.testing.allocator.free(path);
    const stat = (try mod.FileBackend.statPath(std.testing.io, path)).?;
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
}

/// Takes and lets go the exclusive lock of `name` in `scratch` through `node`,
/// then reads the lock file's mode.
///
/// - `io`: I/O implementation the operation runs under.
/// - `scratch`: The directory holding the asset.
/// - `node`: The node addressing the asset.
/// - `name`: The asset's name within `scratch`.
/// - Returns: The lock file's permission bits.
fn lockModeAfterTaking(io: std.Io, scratch: *const mod.Scratch, node: *mod.Node, name: []const u8) !u32 {
    try node.openExclusive();
    node.close();
    const path = try scratch.path(name);
    defer std.testing.allocator.free(path);
    const lock = try node.backend.file.lockPath(path);
    defer std.testing.allocator.free(lock);
    return modeOf(io, lock);
}

/// Makes the lock file of `name` in `scratch` ahead of any session, with `mode`,
/// as an earlier release would have left it.
///
/// - `io`: I/O implementation the operation runs under.
/// - `scratch`: The directory holding the asset.
/// - `node`: The node addressing the asset.
/// - `name`: The asset's name within `scratch`.
/// - `mode`: The lock file's POSIX mode.
fn plantLock(io: std.Io, scratch: *const mod.Scratch, node: *mod.Node, name: []const u8, mode: u32) !void {
    const path = try scratch.path(name);
    defer std.testing.allocator.free(path);
    const lock = try node.backend.file.lockPath(path);
    defer std.testing.allocator.free(lock);
    const file = try std.Io.Dir.createFileAbsolute(io, lock, .{});
    file.close(io);
    try mod.Platform.setMode(io, lock, mode);
}

test "a lock file opens only to those who may write its asset" {
    if (comptime mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const io = std.testing.io;

    // By the asset's own mode: readers who may not write get nothing, since
    // they could hold it otherwise.
    for ([_][2]u32{ .{ 0o644, 0o600 }, .{ 0o664, 0o660 }, .{ 0o646, 0o606 }, .{ 0o666, 0o666 } }) |case| {
        var scratch = try mod.Scratch.init();
        defer scratch.deinit();
        var node = try scratch.node("asset.txt");
        defer node.deinit();
        var seed: std.Io.Reader = .fixed("seed");
        try node.streamFrom(&seed);
        try node.setPermissions(case[0]);
        try std.testing.expectEqual(case[1], try lockModeAfterTaking(io, &scratch, &node, "asset.txt"));
    }

    var scratch = try mod.Scratch.init();
    defer scratch.deinit();

    // No asset yet: by the node's `create_mode`.
    var planned = try scratch.node("planned.txt");
    defer planned.deinit();
    planned.create_mode = 0o664;
    try std.testing.expectEqual(@as(u32, 0o660), try lockModeAfterTaking(io, &scratch, &planned, "planned.txt"));

    // Neither: by the mode the umask gives a new file, as the asset will get.
    const probe_path = try scratch.path("probe.txt");
    defer std.testing.allocator.free(probe_path);
    const probe = try std.Io.Dir.createFileAbsolute(io, probe_path, .{});
    probe.close(io);
    var fresh = try scratch.node("fresh.txt");
    defer fresh.deinit();
    const expected = mod.FileBackend.lockMode(try modeOf(io, probe_path));
    try std.testing.expectEqual(expected, try lockModeAfterTaking(io, &scratch, &fresh, "fresh.txt"));

    // A lock left wider by 2.5.0, which copied the asset's mode, is set by its
    // owner the next time it is taken: by the asset's mode where it exists...
    var shared = try scratch.node("shared.txt");
    defer shared.deinit();
    var seed: std.Io.Reader = .fixed("seed");
    try shared.streamFrom(&seed);
    try shared.setPermissions(0o644);
    try plantLock(io, &scratch, &shared, "shared.txt", 0o644);
    try std.testing.expectEqual(@as(u32, 0o600), try lockModeAfterTaking(io, &scratch, &shared, "shared.txt"));

    // ...else by its own, which the umask decided as it did an asset's.
    for ([_][2]u32{ .{ 0o644, 0o600 }, .{ 0o664, 0o660 } }) |case| {
        var orphan = try scratch.node("orphan.txt");
        defer orphan.deinit();
        try plantLock(io, &scratch, &orphan, "orphan.txt", case[0]);
        try std.testing.expectEqual(case[1], try lockModeAfterTaking(io, &scratch, &orphan, "orphan.txt"));
    }
}

test "a node's create mode makes new files private and leaves existing ones be" {
    if (comptime mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();

    // A session's new asset: private while staged, and once committed.
    var node = try scratch.node("secret.zon");
    defer node.deinit();
    node.create_mode = 0o600;
    try node.openExclusive();
    try node.append("secret");
    try std.testing.expectEqual(@as(u32, 0o600), try modeOf(io, node.backend.file.staged.?.temp_path));
    try node.save();
    const path = try scratch.path("secret.zon");
    defer allocator.free(path);
    try std.testing.expectEqual(@as(u32, 0o600), try modeOf(io, path));

    // The exclusive session's lock file too, so nobody else can hold it.
    var listing = try std.Io.Dir.openDirAbsolute(io, scratch.base, .{ .iterate = true });
    defer listing.close(io);
    var entries = listing.iterate();
    var locks: usize = 0;
    while (try entries.next(io)) |entry| {
        if (!mod.FileBackend.isLockName(entry.name)) {
            continue;
        }
        const lock_path = try scratch.path(entry.name);
        defer allocator.free(lock_path);
        try std.testing.expectEqual(@as(u32, 0o600), try modeOf(io, lock_path));
        locks += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), locks);

    // A raw file it creates.
    var log_node = try scratch.node("run.log");
    defer log_node.deinit();
    log_node.create_mode = 0o600;
    const log_file = try log_node.openFile(.{ .mode = .append, .create = true });
    log_file.close(io);
    const log_path = try scratch.path("run.log");
    defer allocator.free(log_path);
    try std.testing.expectEqual(@as(u32, 0o600), try modeOf(io, log_path));

    // An asset that exists keeps its own mode.
    var shared = try scratch.node("shared.txt");
    defer shared.deinit();
    var first: std.Io.Reader = .fixed("first");
    try shared.streamFrom(&first);
    try shared.setPermissions(0o644);
    shared.create_mode = 0o600;
    var second: std.Io.Reader = .fixed("second");
    try shared.streamFrom(&second);
    const shared_path = try scratch.path("shared.txt");
    defer allocator.free(shared_path);
    try std.testing.expectEqual(@as(u32, 0o644), try modeOf(io, shared_path));
}

test "a file the process cannot open still exists and can be removed" {
    if (comptime mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();

    var node = try scratch.node("sealed.txt");
    defer node.deinit();
    var source: std.Io.Reader = .fixed("sealed");
    try node.streamFrom(&source);
    try node.setPermissions(0o000);

    // Presence and removal need the directory, not the file: neither may open it.
    try std.testing.expect(try node.exists());
    try node.fetchAttributes();
    try std.testing.expectEqual(@as(?u64, 6), node.size);
    try node.remove();
    try std.testing.expect(!try node.exists());
}

test "concurrent appends through one node all land" {
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();

    var node = try scratch.node("contended.bin");
    defer node.deinit();
    var empty: std.Io.Reader = .fixed("");
    try node.streamFrom(&empty);

    // A named type because a task's entry point has to be a function the spawn can
    // name.
    const Worker = struct {
        const Self = @This();

        /// Appends from a task of its own; failures surface as a short file.
        ///
        /// - `target`: The node every task appends to.
        fn run(target: *mod.Node) void {
            var index: usize = 0;
            while (index < 50) : (index += 1) target.append("x") catch {};
        }
    };

    var group: std.Io.Group = .init;
    var workers: usize = 0;
    while (workers < 8) : (workers += 1) {
        group.concurrent(std.testing.io, Worker.run, .{&node}) catch Worker.run(&node);
    }
    group.await(std.testing.io) catch group.cancel(std.testing.io);

    // Two appends reading the same end would land on one offset and lose a byte.
    const bytes = try node.read(.all);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqual(8 * 50, bytes.len);
}

test "a rooted backend refuses to read or write through a link that leads out" {
    if (comptime mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    try scratch.tmp.dir.createDirPath(io, "root/inside");
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "outside" });
    try scratch.tmp.dir.symLink(io, "../outside.txt", "root/escape", .{});
    try scratch.tmp.dir.symLink(io, "..", "root/up", .{});
    try scratch.tmp.dir.symLink(io, "../nowhere.txt", "root/dangling", .{});
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "root/inside/kept.txt", .data = "kept" });
    try scratch.tmp.dir.symLink(io, "inside/kept.txt", "root/alias", .{});
    const root = try scratch.path("root");
    defer allocator.free(root);

    var backend = mod.FileBackend.initRooted(allocator, root);
    defer backend.deinit();

    // A link that stays inside is followed as ever.
    var alias = try mod.Node.init(allocator, io, .{ .block = .empty }, "file:///alias");
    defer alias.deinit();
    const kept = try backend.read(io, &alias, .all);
    defer allocator.free(kept);
    try std.testing.expectEqualStrings("kept", kept);

    // One leading out is refused by every operation that would follow it — read,
    // write, stat, a raw handle — and so is one whose parent leads out.
    var escape = try mod.Node.init(allocator, io, .{ .block = .empty }, "file:///escape");
    defer escape.deinit();
    try std.testing.expectError(mod.StorageError.InvalidUrl, backend.read(io, &escape, .all));
    try std.testing.expectError(mod.StorageError.InvalidUrl, backend.append(io, &escape, "x"));
    try std.testing.expectError(mod.StorageError.InvalidUrl, backend.exists(io, &escape));
    try std.testing.expectError(mod.StorageError.InvalidUrl, backend.openFile(io, &escape, .{ .mode = .read }));
    var through = try mod.Node.init(allocator, io, .{ .block = .empty }, "file:///up/outside.txt");
    defer through.deinit();
    try std.testing.expectError(mod.StorageError.InvalidUrl, backend.read(io, &through, .all));

    // A dangling link cannot be checked, so nothing is created through it.
    var dangling = try mod.Node.init(allocator, io, .{ .block = .empty }, "file:///dangling");
    defer dangling.deinit();
    try std.testing.expectError(mod.StorageError.InvalidUrl, backend.openFile(io, &dangling, .{ .mode = .write, .create = true }));
    try std.testing.expectError(error.FileNotFound, scratch.tmp.dir.statFile(io, "nowhere.txt", .{}));

    // Removal acts on the link, not through it, so an escaping one can still go —
    // and what it pointed at is untouched.
    try backend.remove(io, &escape);
    try std.testing.expectError(error.FileNotFound, scratch.tmp.dir.statFile(io, "root/escape", .{ .follow_symlinks = false }));
    const outside = try scratch.tmp.dir.readFileAlloc(io, "outside.txt", allocator, .limited(64));
    defer allocator.free(outside);
    try std.testing.expectEqualStrings("outside", outside);

    var up = try mod.Node.init(allocator, io, .{ .block = .empty }, "file:///up/");
    defer up.deinit();
    try std.testing.expectError(mod.StorageError.NotADirectory, backend.removeTree(io, &up));
}

test "the confinement check reads a backslash as a separator on windows" {
    for ([_][]const u8{ "..\\..\\Windows\\win.ini", "a\\..\\..\\b", "\\absolute", "C:\\x", "a/..\\..", ".." }) |path| {
        try std.testing.expect(!mod.FileBackend.isConfinedOn(path, true));
    }
    for ([_][]const u8{ "a\\b.txt", "a/b/c", "..a\\b..", "" }) |path| {
        try std.testing.expect(mod.FileBackend.isConfinedOn(path, true));
    }
    // A backslash is an ordinary byte in a POSIX name.
    try std.testing.expect(mod.FileBackend.isConfinedOn("..\\..\\etc", false));
    try std.testing.expect(!mod.FileBackend.isConfinedOn("/etc", false));
}

test "file backend removes a dangling link and a link to a directory as links" {
    if (comptime mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const io = std.testing.io;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    try scratch.tmp.dir.createDirPath(io, "target");
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "target/kept.txt", .data = "kept" });
    try scratch.tmp.dir.symLink(io, "nowhere.txt", "dangling", .{});
    try scratch.tmp.dir.symLink(io, "target", "to-directory", .{});

    // A following stat called the first absent and the second a directory, so
    // neither could be removed.
    for ([_][]const u8{ "dangling", "to-directory" }) |name| {
        var link = try scratch.node(name);
        defer link.deinit();
        try link.remove();
        try std.testing.expectError(error.FileNotFound, scratch.tmp.dir.statFile(io, name, .{ .follow_symlinks = false }));
    }
    const kept = try scratch.tmp.dir.statFile(io, "target/kept.txt", .{});
    try std.testing.expectEqual(std.Io.File.Kind.file, kept.kind);
}

test "file backend refuses to move a directory inside itself" {
    const io = std.testing.io;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    try scratch.tmp.dir.createDirPath(io, "tree/sub");
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "tree/leaf.txt", .data = "x" });

    var tree = try scratch.node("tree/");
    defer tree.deinit();
    var inside = try scratch.node("tree/sub/");
    defer inside.deinit();
    try std.testing.expectError(mod.StorageError.InvalidUrl, tree.moveTo(&inside));
    try std.testing.expectEqual(std.Io.File.Kind.file, (try scratch.tmp.dir.statFile(io, "tree/leaf.txt", .{})).kind);
}

test "a session works on a long name and stays out of listings while open" {
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();

    // Long enough that the name plus the old temp suffix passed the 255-byte limit.
    const long_name: [230]u8 = @splat('n');
    var node = try scratch.node(&long_name);
    defer node.deinit();
    try node.open();
    try node.append("staged");

    // The session's temp file sits in the directory now; neither view shows it.
    var directory = try scratch.node("./");
    defer directory.deinit();
    var children = try directory.list();
    defer children.close();
    try std.testing.expectEqual(@as(?[]const u8, null), try children.next());
    var walk = try directory.enumerate();
    defer walk.close();
    try std.testing.expectEqual(@as(?[]const u8, null), try walk.next());

    try node.save();
    const bytes = try node.read(.all);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("staged", bytes);
}

test "an exclusive session never opens its lock through a link" {
    if (comptime mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();

    var node = try scratch.node("guarded.zon");
    defer node.deinit();
    const path = try scratch.path("guarded.zon");
    defer allocator.free(path);
    const lock_path = try node.backend.file.lockPath(path);
    defer allocator.free(lock_path);
    const planted = try scratch.path("planted");
    defer allocator.free(planted);

    // A dangling link at the predictable name: followed, the create would make
    // the file it points at, wherever that is, and lock it.
    try std.Io.Dir.symLinkAbsolute(io, planted, lock_path, .{});
    try std.testing.expectError(mod.StorageError.Permission, node.openExclusive());
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, planted, .{}));
    try std.testing.expect(!node.isOpen());

    // A live one is refused as well, the file it leads to untouched.
    var target = try scratch.node("planted");
    defer target.deinit();
    var bytes: std.Io.Reader = .fixed("victim");
    try target.streamFrom(&bytes);
    try std.testing.expectError(mod.StorageError.Permission, node.openExclusive());
    try std.testing.expect(!node.isOpen());
}

test "a lock file is no wider than its asset, and its owner can always take it" {
    if (comptime mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();

    // No `create_mode`: the lock is still no wider than the private asset.
    var private = try scratch.node("private.zon");
    defer private.deinit();
    var first: std.Io.Reader = .fixed("first");
    try private.streamFrom(&first);
    try private.setPermissions(0o600);
    try private.openExclusive();
    private.close();
    const private_path = try scratch.path("private.zon");
    defer allocator.free(private_path);
    const private_lock = try private.backend.file.lockPath(private_path);
    defer allocator.free(private_lock);
    try std.testing.expectEqual(@as(u32, 0o600), try modeOf(io, private_lock));

    // A read-only asset's lock still opens to its owner, who may replace it.
    var frozen = try scratch.node("frozen.zon");
    defer frozen.deinit();
    var second: std.Io.Reader = .fixed("second");
    try frozen.streamFrom(&second);
    try frozen.setPermissions(0o400);
    try frozen.openExclusive();
    frozen.close();
    const frozen_path = try scratch.path("frozen.zon");
    defer allocator.free(frozen_path);
    const frozen_lock = try frozen.backend.file.lockPath(frozen_path);
    defer allocator.free(frozen_lock);
    try std.testing.expectEqual(@as(u32, 0o600), try modeOf(io, frozen_lock));
}

test "openFile with create re-modes nothing and creates nothing through a dangling link" {
    if (comptime mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();

    // A file already there keeps its mode, whatever the node would create with.
    var shared = try scratch.node("shared.log");
    defer shared.deinit();
    var first: std.Io.Reader = .fixed("first");
    try shared.streamFrom(&first);
    try shared.setPermissions(0o644);
    shared.create_mode = 0o600;
    const opened = try shared.openFile(.{ .mode = .append, .create = true });
    opened.close(io);
    const shared_path = try scratch.path("shared.log");
    defer allocator.free(shared_path);
    try std.testing.expectEqual(@as(u32, 0o644), try modeOf(io, shared_path));

    // A dangling link is not created through.
    const nowhere = try scratch.path("nowhere.log");
    defer allocator.free(nowhere);
    const link_path = try scratch.path("link.log");
    defer allocator.free(link_path);
    try std.Io.Dir.symLinkAbsolute(io, nowhere, link_path, .{});
    var link = try scratch.node("link.log");
    defer link.deinit();
    try std.testing.expectError(mod.StorageError.NotFound, link.openFile(.{ .mode = .append, .create = true }));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, nowhere, .{}));
}

test "a cancelled wait for an asset's lock ends with Cancelled" {
    if (comptime mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const io = std.testing.io;
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();

    var holder = try scratch.node("contended.zon");
    defer holder.deinit();
    try holder.openExclusive();
    defer holder.close();

    var waiter = try scratch.node("contended.zon");
    defer waiter.deinit();
    var task = try io.concurrent(mod.Node.openExclusive, .{&waiter});
    try std.Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(100), .clock = .awake }, io);
    try std.testing.expectError(mod.StorageError.Cancelled, task.cancel(io));
    try std.testing.expect(!waiter.isOpen());
}

test "a lock name is exactly the shape lockPath writes" {
    const allocator = std.testing.allocator;
    var backend = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer backend.deinit();

    const written = try backend.lockPath("/data/settings.zon");
    defer allocator.free(written);
    try std.testing.expect(mod.FileBackend.isLockName(std.Io.Dir.path.basename(written)));
    try std.testing.expect(mod.FileBackend.isSidecarName(std.Io.Dir.path.basename(written)));

    // A caller's own asset sharing the prefix and suffix is still an asset.
    try std.testing.expect(!mod.FileBackend.isLockName(".zigstorage-backup.lock"));
    try std.testing.expect(!mod.FileBackend.isLockName(".zigstorage-0123456789abcdeg.lock"));
    try std.testing.expect(!mod.FileBackend.isLockName(".zigstorage-0123456789abcdef0.lock"));
    try std.testing.expect(!mod.FileBackend.isSidecarName(".zigstorage-backup.lock"));
}
