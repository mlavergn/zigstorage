const std = @import("std");
const log = std.log.scoped(.zigstorage_container_backend);
const mod = @import("module.zig");

/// The `container://` backend: a resolver over the local application container.
///
/// A container is local by definition, so the host is empty or `localhost`; any
/// other host is rejected. The whole path is relative to the container, which
/// names no directory of its own: `container:///settings.json` resolves to
/// `~/Library/Application Support/com.example.App/settings.json` on macOS.
///
/// **The container directory is derived, never spelled in the URL.** It is the
/// platform's per-user data directory plus the application's identifier — the
/// main bundle's, or the executable's name when the process has no bundle. One
/// URL therefore resolves correctly on all three platforms, and two applications
/// sharing a path never collide, which is the entire reason this scheme exists
/// instead of `file://`.
///
/// **Sandboxing needs no branch.** A sandboxed macOS process is handed a `HOME`
/// already pointing inside `~/Library/Containers/<identifier>/Data`, so the one
/// expression resolves to the sandbox container there and to the plain home
/// directory everywhere else.
///
/// Stateless apart from its configuration: it resolves the address to a real
/// `file://` node and forwards every operation to the file backend, inheriting
/// atomic creates, positional reads, and parent-directory creation with no
/// duplicated I/O. The resolved `file://` path may surface in a thrown error, and
/// `enumerate` yields `file://` URLs — both accepted, and both true of the Swift
/// package.
///
/// **Every operation resolves, including the ones a session makes redundant.**
/// Skipping the resolution when `isOpen` reports a staged session looks free —
/// the file backend does ignore the node it is handed while one is open — but the
/// check is unsynchronised, so a session ending between the check and the call
/// left the file backend resolving a `container://` address as though it were a
/// `file://` one: `x.json` became `/x.json`, under the filesystem root rather
/// than the configured base. Resolving unconditionally costs one `allocPrint` on
/// a path that is already doing I/O, and removes the window rather than
/// narrowing it.
pub const ContainerBackend = struct {
    const Self = @This();

    /// The scheme this backend owns.
    pub const scheme: mod.Scheme = .container;

    /// Upper bound on an executable path read back from the process.
    const path_max: usize = 4096;

    allocator: std.mem.Allocator,
    /// The process environment. `std.Io` exposes no environment access, so this
    /// arrives as an explicit capability rather than being read from a global —
    /// which is also what lets tests drive resolution hermetically.
    environ: std.process.Environ,
    /// The file backend every resolved address is forwarded to.
    ///
    /// Owned by value rather than borrowed. A file backend holds nothing unique —
    /// its temp-file counter is process-wide — so a private one costs a word and
    /// removes the interior pointer that a borrow would need, along with every way
    /// that pointer could go stale when this value is moved or returned.
    file: mod.FileBackend,
    /// Overrides the container directory outright, owned.
    ///
    /// Replaces the whole resolved directory, identifier included — an override is
    /// the container, not the directory one is derived beneath, so a rooted backend
    /// never reads the environment or the bundle at all. That is what makes it a
    /// hermetic test seam, and it matches Swift's `init(applicationSupport:)` and
    /// the FFI's per-instance override: a node owns its backend, so writing the
    /// override here cannot affect any other node. Owned rather than borrowed
    /// because it has to outlive the call that set it — a session spans several.
    root: ?[]const u8 = null,
    /// Whether `root` was allocated here and must be freed.
    owns_root: bool = false,
    /// The application identifier the container directory is named for, owned.
    ///
    /// A process invariant that costs a bundle lookup or a syscall to read, so it
    /// is resolved once and kept. Stays null when `root` overrides the directory,
    /// since nothing then depends on it.
    identifier: ?[]const u8 = null,
    /// Guards `root`, `owns_root` and `identifier`, and nothing else.
    ///
    /// A per-call override is written onto this backend while an earlier call on
    /// the same node may still be resolving through it, so a reader takes its own
    /// copy under this lock rather than borrowing — a replaced root is then free to
    /// go the moment it is replaced. Held for a copy and never across an `Io`
    /// operation.
    root_lock: std.Io.Mutex = .init,

    /// Creates a backend that resolves its base directory from `environ`.
    ///
    /// Takes the environment as a capability because `std.Io` exposes none, which
    /// is also what lets a test resolve a container without touching the real
    /// home directory.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `environ`: Process environment the base directory is resolved from.
    /// - Returns: The initialised value.
    pub fn init(allocator: std.mem.Allocator, environ: std.process.Environ) Self {
        return Self{ .allocator = allocator, .environ = environ, .file = .init(allocator, environ) };
    }

    /// Creates a backend pinned to an explicit base directory.
    ///
    /// The seam that keeps a test off the developer's real Library: `root`
    /// replaces the whole resolved directory, identifier included, so the path is
    /// pinned rather than merely redirected.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `root`: Base directory to resolve against.
    /// - Returns: The initialised value.
    pub fn initRooted(allocator: std.mem.Allocator, root: []const u8) Self {
        return Self{
            .allocator = allocator,
            .environ = .{ .block = .empty },
            // No environment: an override names the directory outright, so nothing
            // here has one to resolve.
            .file = .init(allocator, .{ .block = .empty }),
            .root = root,
        };
    }

    /// Releases the backend, the file backend it forwards through, the resolved
    /// identifier, and any owned container-directory override.
    ///
    /// The container's contents are untouched: they live in the filesystem and outlive
    /// every backend that reached them. Any path previously handed to `setRoot` is
    /// invalidated, and the cached application identifier is discarded, so a later
    /// backend resolves it again.
    pub fn deinit(self: *Self) void {
        if (self.identifier) |old| {
            self.allocator.free(old);
        }
        self.identifier = null;
        if (self.owns_root) {
            if (self.root) |old| {
                self.allocator.free(old);
            }
        }
        self.owns_root = false;
        self.root = null;
        self.file.deinit();
    }

    /// Replaces the container directory this backend resolves against, or returns
    /// to deriving it.
    ///
    /// `path` becomes the container outright, so no identifier is appended beneath
    /// it; null drops the override, so the directory is derived from the platform and
    /// the application again. The override lasts until it is replaced, so it holds
    /// across a session's `open`, appends, and `save`. `path` need not outlive the
    /// call, and an operation already resolving through the previous root is
    /// unaffected.
    ///
    /// - `io`: I/O implementation the lock waits through.
    /// - `path`: The container directory to resolve against, or null to derive it.
    pub fn setRoot(self: *Self, io: std.Io, path: ?[]const u8) mod.StorageError!void {
        // Copied so the value outlives the caller's buffer, which for the FFI is a
        // C string that may be freed the moment the submitting call returns.
        const copy = if (path) |text| try self.allocator.dupe(u8, text) else null;
        self.root_lock.lockUncancelable(io);
        // The FFI states the override on every call, so an unchanged one is the
        // common case and costs no swap.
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

    /// Copies the container-directory override, or reports there is none.
    ///
    /// How another node inherits this one's container without reading a field an
    /// override may be replacing.
    ///
    /// - `io`: I/O implementation the lock waits through.
    /// - Returns: The override, owned by the caller, or null when the directory is derived.
    pub fn rootOverride(self: *Self, io: std.Io) mod.StorageError!?[]const u8 {
        self.root_lock.lockUncancelable(io);
        defer self.root_lock.unlock(io);
        const root = self.root orelse return null;
        return try self.allocator.dupe(u8, root);
    }

    /// Reads up to `range` bytes of the resolved asset.
    ///
    /// Resolves the address and hands the work to the file backend, which is the
    /// whole of what this scheme adds: the directory is derived rather than
    /// spelled, and everything below it is an ordinary file operation.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to read.
    /// - `range`: The byte range to read; defaults to the whole asset.
    /// - Returns: The bytes read, zero-based and owned by the caller.
    pub fn read(self: *Self, io: std.Io, node: *mod.Node, range: mod.Range) mod.StorageError![]u8 {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.read(io, &resolved, range);
    }

    /// Writes up to `range` bytes of the resolved asset into `sink`.
    ///
    /// Resolves the address and hands the work to the file backend, which is the
    /// whole of what this scheme adds: the directory is derived rather than
    /// spelled, and everything below it is an ordinary file operation.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to stream.
    /// - `sink`: Where the bytes are written.
    /// - `range`: The byte range to stream; defaults to the whole asset.
    pub fn streamTo(self: *Self, io: std.Io, node: *mod.Node, sink: *std.Io.Writer, range: mod.Range) mod.StorageError!void {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.streamTo(io, &resolved, sink, range);
    }

    /// Begins a replacement of the resolved asset, staged until `save` commits it.
    ///
    /// The staged contents start empty: this is a replacement, not an edit of what
    /// is already there. Nothing is visible to a reader until the commit, and the
    /// previous contents stand until then.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to replace.
    pub fn open(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        // Resolved once, here: the file backend keeps the destination path for the
        // whole session, so the later calls never re-resolve. Only the address is
        // carried over — disk records no content type, so copying one onto a node
        // that is discarded on the next line would allocate for nothing.
        return self.file.open(io, &resolved);
    }

    /// Ends the write session without committing it, leaving the asset untouched.
    ///
    /// Needs no resolution: the session lives in the file backend this one owns,
    /// so there is no address left to translate.
    ///
    /// - `io`: I/O implementation the operation runs under.
    pub fn close(self: *Self, io: std.Io) void {
        self.file.close(io);
    }

    /// Reports whether a replacement is staged and awaiting `save`.
    ///
    /// Answers from the file backend this one owns, so a container node reports
    /// the same session state the file operations act on.
    /// - Returns: Whether a session is open.
    pub fn isOpen(self: *const Self) bool {
        return self.file.isOpen();
    }

    /// Overwrites part of the resolved asset, which must already exist.
    ///
    /// Resolves the address and hands the work to the file backend, which is the
    /// whole of what this scheme adds: the directory is derived rather than
    /// spelled, and everything below it is an ordinary file operation.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to overwrite.
    /// - `bytes`: The contents to lay down.
    /// - `offset`: Where the overwrite starts.
    /// - `length`: How much of `bytes` to use.
    pub fn write(self: *Self, io: std.Io, node: *mod.Node, bytes: []const u8, offset: u64, length: u64) mod.StorageError!void {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.write(io, &resolved, bytes, offset, length);
    }

    /// Appends to the resolved asset, which must already exist.
    ///
    /// Resolves the address and hands the work to the file backend, which is the
    /// whole of what this scheme adds: the directory is derived rather than
    /// spelled, and everything below it is an ordinary file operation.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to extend.
    /// - `bytes`: The bytes to append.
    pub fn append(self: *Self, io: std.Io, node: *mod.Node, bytes: []const u8) mod.StorageError!void {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.append(io, &resolved, bytes);
    }

    /// Shrinks the resolved asset to at most `length` bytes.
    ///
    /// Truncation is shrink-only: a length at or past the current size is a no-op
    /// rather than a zero-extension. Resolves the address and hands the work to the
    /// file backend, which is the whole of what this scheme adds: the directory is
    /// derived rather than spelled, and everything below it is an ordinary file
    /// operation.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to shrink.
    /// - `length`: The size to shrink to.
    pub fn truncate(self: *Self, io: std.Io, node: *mod.Node, length: u64) mod.StorageError!void {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.truncate(io, &resolved, length);
    }

    /// Commits a staged replacement, or makes the resolved asset durable when none
    /// is staged.
    ///
    /// Resolves the address and hands the work to the file backend, so the commit is
    /// the file backend's: the staged contents are flushed and renamed into place as
    /// one step, and a reader sees the previous contents or the new ones. With nothing
    /// staged it is a plain durability barrier over the resolved file. A failure to
    /// flush is `NotDurable`, which says the write may have landed and must not simply
    /// be repeated.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to commit or make durable.
    pub fn save(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.save(io, &resolved);
    }

    /// Opens a walk over the resolved directory.
    ///
    /// The URLs it yields are `file://` ones rather than `container://` ones.
    ///
    /// The walk runs over real paths, so the addresses it yields are the ones that
    /// name those paths — re-deriving container addresses from them would invent a
    /// mapping the walk never had.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory whose contents are walked.
    /// - Returns: An open walk; the caller must close it.
    pub fn enumerate(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!mod.NodeIterator {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.enumerate(io, &resolved);
    }

    /// Populates the passed `container://` node from the resolved file.
    ///
    /// Copies back onto the caller's node rather than the resolved one, which is
    /// the only node the caller holds.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset whose attributes are filled in.
    pub fn fetchAttributes(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();

        try self.file.fetchAttributes(io, &resolved);
        // Copy back onto the address the caller actually holds.
        node.size = resolved.size;
        node.created = resolved.created;
        node.modified = resolved.modified;
        try node.setContentType(resolved.content_type);
        try node.setEtag(resolved.etag);
        try node.setOwner(resolved.owner);
    }

    /// Deletes the resolved asset, failing if it is not there.
    ///
    /// Resolves the address and hands the work to the file backend, which is the
    /// whole of what this scheme adds: the directory is derived rather than
    /// spelled, and everything below it is an ordinary file operation.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to delete.
    pub fn remove(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        // A link is unlinked rather than followed, so only its parents are held to
        // the container — which lets a link leading out still be removed.
        var resolved = try self.fileLinkNode(io, node);
        defer resolved.deinit();
        return self.file.remove(io, &resolved);
    }

    /// Moves the asset to `dest`, returning the address it landed at.
    ///
    /// Resolves both addresses beneath this container and forwards to the file
    /// backend, so `mv`'s rule, the cross-device fallback and the mtime touch are
    /// the file backend's single implementation rather than a second one here.
    ///
    /// The answer comes back in `container://` terms. The container directory is
    /// never spelled in a URL, so the resolved `file://` address cannot simply be
    /// handed on — but whether the move nested is all that has to survive the trip,
    /// and the resolved addresses say it: a landing that is not the destination is
    /// one inside it.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to move.
    /// - `dest`: Where to move it; a directory address takes it inside.
    /// - Returns: The canonical address the asset landed at, owned by the caller.
    pub fn move(self: *Self, io: std.Io, node: *mod.Node, dest: *mod.Node) mod.StorageError![]u8 {
        const target_backend = switch (dest.backend) {
            .container => |*backend| backend,
            else => return mod.StorageError.InvalidUrl,
        };
        // Both addresses are resolved through *this* container, which is only
        // correct when the destination names the same one: a destination node with
        // a root of its own would otherwise be moved into this container while the
        // address handed back named the other. One with no override has nothing to
        // disagree with — it resolves here, and `Node.moveTo` hands the landed node
        // this container's root.
        if (try target_backend.rootOverride(io)) |there| {
            defer target_backend.allocator.free(there);
            const here = try self.containerDirectory(io);
            defer self.allocator.free(here);
            if (!std.mem.eql(u8, here, there)) {
                log.debug("{s}:{d} :: move between different containers [{s}] [{s}]", .{ @src().file, @src().line, here, there });
                return mod.StorageError.InvalidUrl;
            }
        }

        var source = try self.fileNode(io, node);
        defer source.deinit();
        var target = try self.fileNode(io, dest);
        defer target.deinit();

        const landed = try self.file.move(io, &source, &target);
        defer self.allocator.free(landed);

        if (std.mem.eql(u8, landed, target.urlString())) {
            return self.allocator.dupe(u8, dest.urlString()) catch mod.StorageError.OutOfMemory;
        }
        // Whether the child is a directory comes from the address the file backend
        // landed on rather than from how the caller spelled the source, since a
        // directory can be addressed without the trailing slash that marks one.
        const name = std.Io.Dir.path.basenamePosix(node.path());
        const child_is_directory = std.mem.endsWith(u8, landed, "/");
        return mod.NodeUrl.childUrl(self.allocator, dest.urlString(), name, child_is_directory);
    }

    /// Reports whether anything exists at the resolved path.
    ///
    /// Resolves the address and hands the work to the file backend, which is the
    /// whole of what this scheme adds: the directory is derived rather than
    /// spelled, and everything below it is an ordinary file operation.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset or directory to test for.
    /// - Returns: Whether anything exists at the address.
    pub fn exists(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!bool {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.exists(io, &resolved);
    }

    /// Reports the bytes free to this user on the volume holding the container.
    ///
    /// Resolves the address and hands the work to the file backend, so a container
    /// not yet created measures the volume its nearest existing ancestor sits on.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address whose volume to measure.
    /// - Returns: The available bytes, or null when the platform does not say.
    pub fn availableSpace(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!?u64 {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.availableSpace(io, &resolved);
    }

    /// Creates the resolved directory and every missing parent beneath the container.
    ///
    /// Resolved through the container's confinement first, so no spelling of the
    /// address can create anything outside it; the file backend does the rest,
    /// including setting `mode` on the leaf after creation.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory to create.
    /// - `mode`: The POSIX mode for the leaf, or null for the platform default.
    pub fn createDirectory(self: *Self, io: std.Io, node: *mod.Node, mode: ?u32) mod.StorageError!void {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.createDirectory(io, &resolved, mode);
    }

    /// Sets the POSIX mode of the resolved asset or directory.
    ///
    /// Resolves the address and hands the work to the file backend, which is the
    /// whole of what this scheme adds: the directory is derived rather than
    /// spelled, and everything below it is an ordinary file operation.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset or directory whose mode is set.
    /// - `mode`: The POSIX mode to apply.
    pub fn setPermissions(self: *Self, io: std.Io, node: *mod.Node, mode: u32) mod.StorageError!void {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.setPermissions(io, &resolved, mode);
    }

    /// Removes the resolved directory and everything beneath it.
    ///
    /// Resolved through the container's confinement first, so no spelling of the
    /// address reaches outside it. The container itself — an empty path — is refused
    /// with `InvalidUrl` here, since once resolved it is an ordinary absolute path
    /// the file backend could not tell apart from any other.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory to remove.
    pub fn removeTree(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        if (std.mem.trimEnd(u8, node.path(), "/").len == 0) {
            log.debug("{s}:{d} :: refusing to remove the container [{s}]", .{ @src().file, @src().line, node.urlString() });
            return mod.StorageError.InvalidUrl;
        }
        // The leaf is examined without following links, so only its parents are
        // held to the container.
        var resolved = try self.fileLinkNode(io, node);
        defer resolved.deinit();
        return self.file.removeTree(io, &resolved);
    }

    /// Snapshots the immediate children of the resolved directory, as `container://`
    /// addresses.
    ///
    /// Unlike `enumerate`, which yields the real `file://` paths it walks, each child
    /// is addressed beneath the caller's own `container://` URL: one level has no
    /// mapping to invent, and an address in this scheme is what keeps a node built
    /// from it inside the container.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory whose children are listed.
    /// - Returns: An open listing; the caller must close it.
    pub fn list(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!mod.NodeIterator {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.listChildren(io, &resolved, node.urlString());
    }

    /// Removes stale temp files from the resolved directory, confined to the container.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory to sweep.
    /// - `older_than`: How long a temp file must have gone unmodified.
    /// - Returns: How many were removed.
    pub fn removeTemps(self: *Self, io: std.Io, node: *mod.Node, older_than: std.Io.Duration) mod.StorageError!usize {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.removeTemps(io, &resolved, older_than);
    }

    /// Opens the resolved file as a raw handle, confined to the container.
    ///
    /// Resolved through the container's confinement first, so no spelling of the
    /// address opens anything outside it; the file backend does the rest.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The file to open.
    /// - `options`: The mode, and whether to create or truncate.
    /// - Returns: The open file; the caller must close it.
    pub fn openFile(self: *Self, io: std.Io, node: *mod.Node, options: mod.OpenFileOptions) mod.StorageError!std.Io.File {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.openFile(io, &resolved, options);
    }

    /// Begins an exclusive session on the resolved asset, confined to the
    /// container, as `FileBackend.openExclusive` does.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to replace.
    pub fn openExclusive(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.openExclusive(io, &resolved);
    }

    /// Refuses reading a link: not yet in a container, where a target
    /// would have to stay confined.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address asked about.
    /// - Returns: `Unsupported`, always.
    pub fn readLink(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!?[]u8 {
        _ = .{ self, io };
        log.debug("{s}:{d} :: container has no links [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Refuses making a link: not yet in a container, where a target
    /// would have to stay confined.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address asked about.
    /// - `target`: The target asked for.
    /// - Returns: `Unsupported`, always.
    pub fn createLink(self: *Self, io: std.Io, node: *mod.Node, target: []const u8) mod.StorageError!void {
        _ = .{ self, io, target };
        log.debug("{s}:{d} :: container has no links [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Resolves the address through every symbolic link, as a `container://` address.
    ///
    /// The real path must still sit inside the container's own real directory: an
    /// address whose links lead out of it is `InvalidUrl`, so following a link can
    /// never be a way out of the container.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address to resolve.
    /// - Returns: The canonical `container://` URL, owned by the caller.
    pub fn resolveLinks(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError![]u8 {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        const real = try self.file.realPathOwned(io, &resolved);
        defer self.allocator.free(real);

        const base = try self.containerDirectory(io);
        defer self.allocator.free(base);
        const inside = try self.file.beneath(io, base, real);

        var text: std.Io.Writer.Allocating = .init(self.allocator);
        defer text.deinit();
        mod.NodeUrl.writePathUrl(&text.writer, "container", inside, mod.FileBackend.isDirectoryPath(io, real)) catch return mod.StorageError.OutOfMemory;
        return text.toOwnedSlice() catch mod.StorageError.OutOfMemory;
    }

    /// Resolves a container address to the `file://` node addressing the same asset.
    ///
    /// A throwaway carrier for the address: the file backend this one owns does
    /// the work, so the backend the carrier builds for itself is never used.
    ///
    /// - `io`: I/O implementation the resolved node carries.
    /// - `node`: The `container://` address to resolve.
    /// - Returns: The resolved `file://` node; the caller must deinit it.
    fn fileNode(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!mod.Node {
        return self.carrierNode(io, node, true);
    }

    /// Resolves a container address for an operation acting on a link rather than
    /// through it, so only the link's parents are held to the container.
    ///
    /// - `io`: I/O implementation the resolved node carries.
    /// - `node`: The `container://` address to resolve.
    /// - Returns: The resolved `file://` node; the caller must deinit it.
    fn fileLinkNode(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!mod.Node {
        return self.carrierNode(io, node, false);
    }

    /// Builds the `file://` carrier for a resolved container address.
    ///
    /// - `io`: I/O implementation the resolved node carries.
    /// - `node`: The `container://` address to resolve.
    /// - `follows_leaf`: Whether the operation follows a link at the address itself.
    /// - Returns: The resolved `file://` node; the caller must deinit it.
    fn carrierNode(self: *Self, io: std.Io, node: *mod.Node, follows_leaf: bool) mod.StorageError!mod.Node {
        const resolved = try self.resolve(io, node, follows_leaf);
        defer self.allocator.free(resolved);

        // Escaped as `initPath` escapes a path: the resolved path is a real
        // filesystem name, and a `%` or space in it is not a URL escape.
        var url: std.Io.Writer.Allocating = .init(self.allocator);
        defer url.deinit();
        mod.NodeUrl.writeFileUrl(&url.writer, resolved, std.mem.endsWith(u8, resolved, "/")) catch return mod.StorageError.OutOfMemory;
        // The resolved node is an address carrier for `self.file`, which does the
        // work; the backend it builds for itself is an empty struct and unused.
        // It carries the mode new files get, too.
        var carrier = try mod.Node.init(self.allocator, io, .{ .block = .empty }, url.written());
        carrier.create_mode = node.create_mode;
        return carrier;
    }

    /// Maps a container address to a real filesystem path.
    ///
    /// The whole of the scheme: everything above is forwarding, and this is where
    /// a spelled-nowhere directory becomes a real one.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address to resolve.
    /// - `follows_leaf`: Whether the operation follows a link at the address itself.
    /// - Returns: The resolved path, owned by the caller.
    fn resolve(self: *Self, io: std.Io, node: *mod.Node, follows_leaf: bool) mod.StorageError![]const u8 {
        const host = node.host();
        if (!std.ascii.eqlIgnoreCase(host, "localhost")) {
            log.debug("{s}:{d} :: container host must be empty or localhost [{s}]", .{
                @src().file, @src().line, host,
            });
            return mod.StorageError.InvalidUrl;
        }

        // The container is a root, and joining onto a root confines nothing on its
        // own: a `..` survives canonicalisation, so the join would hand the
        // operating system a way back out of the container the address names.
        const path = node.path();
        if (!mod.FileBackend.isConfined(path)) {
            log.debug("{s}:{d} :: address escapes the container [{s}]", .{
                @src().file, @src().line, path,
            });
            return mod.StorageError.InvalidUrl;
        }

        const base = try self.containerDirectory(io);
        defer self.allocator.free(base);

        // The whole path is relative to the container, which names no directory of
        // its own, so an empty path addresses the container itself.
        const joined = if (path.len == 0)
            try self.allocator.dupe(u8, base)
        else
            try self.allocator.print("{s}/{s}", .{ base, path });
        errdefer self.allocator.free(joined);
        // The spelling is inside the container; a link inside it can still lead out,
        // and every operation the file backend runs would follow it.
        try self.file.requireBeneath(io, base, joined, follows_leaf);
        return joined;
    }

    /// Resolves the directory this application's container addresses sit beneath.
    ///
    /// Derived rather than configured, so one URL resolves correctly on every
    /// platform and two applications can never write the same path.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - Returns: The container directory, owned by the caller.
    fn containerDirectory(self: *Self, io: std.Io) mod.StorageError![]const u8 {
        // Copied rather than borrowed, override included: the caller holds it across
        // I/O, and a per-call override may replace it on another thread meanwhile.
        if (try self.rootOverride(io)) |root| {
            return root;
        }

        const name = try self.applicationIdentifier(io);

        // The layout beneath the user's home is an OS invariant, not
        // configuration, so each platform spells its own.
        return try mod.Platform.containerDirectory(self.allocator, self.environ, name) orelse return Self.missingHome();
    }

    /// Resolves the name this application's container directory takes.
    ///
    /// The main bundle's identifier, or the executable's name when the process has no
    /// bundle — which is what makes one address resolve somewhere of its own for a CLI
    /// or a test runner as well as for a shipped application. Resolved once and cached
    /// for the backend's life, since it cannot change while the process runs. Fails
    /// with `InvalidUrl` when the process offers neither.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - Returns: The identifier, borrowed for as long as this backend lives.
    fn applicationIdentifier(self: *Self, io: std.Io) mod.StorageError![]const u8 {
        {
            self.root_lock.lockUncancelable(io);
            defer self.root_lock.unlock(io);
            if (self.identifier) |cached| {
                return cached;
            }
        }

        // Resolved once and kept: it cannot change while the process runs, and both
        // sources cost more than the string does. Resolved outside the lock, which
        // is never held across `Io`, so two first calls may both resolve it.
        var buffer: [Self.path_max]u8 = undefined;
        const resolved = mod.Platform.applicationIdentifier(&buffer) orelse try Self.executableName(io, &buffer);
        if (resolved.len == 0) {
            return Self.missingIdentifier();
        }

        const owned = try self.allocator.dupe(u8, resolved);
        self.root_lock.lockUncancelable(io);
        defer self.root_lock.unlock(io);
        // The first to publish wins; once published it never changes, so a borrow
        // of it is good for the backend's life.
        if (self.identifier) |cached| {
            self.allocator.free(owned);
            return cached;
        }
        self.identifier = owned;
        return owned;
    }

    /// Reads the running executable's name, without a Windows extension.
    ///
    /// The fallback for a process with no bundle — a CLI or a test runner — so a
    /// container address still resolves somewhere of its own.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `buffer`: Where the executable path is read into.
    /// - Returns: The executable name, written into `buffer`.
    fn executableName(io: std.Io, buffer: []u8) mod.StorageError![]const u8 {
        const length = std.process.executablePath(io, buffer) catch |err| {
            log.debug("{s}:{d} :: no executable path to name the container after [{t}]", .{
                @src().file, @src().line, err,
            });
            return mod.StorageError.InvalidUrl;
        };

        return mod.Platform.executableStem(std.Io.Dir.path.basename(buffer[0..length]));
    }

    /// Rejects an address whose container cannot be located.
    ///
    /// Reached when the environment names no home directory to resolve the container
    /// against, which makes the address unresolvable rather than the asset missing —
    /// so it is `InvalidUrl` rather than `NotFound`. Logs the reason, since the error
    /// alone cannot say which of the address's parts was at fault.
    ///
    /// - Returns: Always `InvalidUrl`.
    fn missingHome() mod.StorageError {
        log.debug("{s}:{d} :: no home directory in the environment", .{ @src().file, @src().line });
        return mod.StorageError.InvalidUrl;
    }

    /// Rejects an address whose container cannot be named.
    ///
    /// Reached when the process offers neither a bundle identifier nor an executable
    /// name, leaving nothing to name the container directory after. Logs the reason,
    /// since the error alone cannot say which of the two sources was missing.
    ///
    /// - Returns: Always `InvalidUrl`.
    fn missingIdentifier() mod.StorageError {
        log.debug("{s}:{d} :: no bundle identifier or executable name", .{ @src().file, @src().line });
        return mod.StorageError.InvalidUrl;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

/// Builds a stand-in environment for the resolution tests.
///
/// Lets container resolution be tested without reading the real environment or
/// touching the developer's home directory, which is what keeps the cases hermetic.
/// The entries are comptime-known, so the environment borrows them rather than
/// owning anything.
///
/// Windows has no environment block to stand in for — `std.process.Environ` there
/// can only name the real one — so a test built on this is skipped there.
///
/// - `entries`: Environment entries, NUL-terminated.
/// - Returns: A stand-in environment; `SkipZigTest` on Windows.
fn fakeEnviron(comptime entries: [:null]const ?[*:0]const u8) !std.process.Environ {
    return if (comptime mod.Platform.is_windows) error.SkipZigTest else std.process.Environ{ .block = .{ .slice = entries } };
}

test "a container refuses an address that climbs out of it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var backend = mod.ContainerBackend.initRooted(allocator, "/tmp/zigstorage-pinned");
    defer backend.deinit();

    // Joining onto the container confines nothing on its own: without this rule the
    // address below resolves to `/tmp/zigstorage-pinned/../../etc/passwd`, which the
    // operating system reads as `/etc/passwd`.
    for ([_][]const u8{
        "container:///../../etc/passwd",
        "container:///%2e%2e/%2e%2e/etc/passwd",
        "container:///a/../../../etc/passwd",
    }) |text| {
        var node = try mod.Node.init(allocator, io, .{ .block = .empty }, text);
        defer node.deinit();
        try std.testing.expectError(mod.StorageError.InvalidUrl, backend.read(io, &node, .all));
        try std.testing.expectError(mod.StorageError.InvalidUrl, backend.exists(io, &node));
    }
}

test "container backend passes the conformance suite" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.ContainerBackend.initRooted(allocator, temp.base);
    defer backend.deinit();

    try mod.BackendConformance.runAll(
        mod.ContainerBackend,
        &backend,
        allocator,
        io,
        "container://",
    );
    var other = mod.ContainerBackend.initRooted(allocator, temp.base);
    defer other.deinit();
    try mod.BackendConformance.runExclusive(mod.ContainerBackend, &backend, &other, allocator, io, "container://");
}

test "container backend accepts an empty host and localhost" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.ContainerBackend.initRooted(allocator, temp.base);
    defer backend.deinit();

    var empty_host = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container:///a.json");
    defer empty_host.deinit();
    try backend.open(io, &empty_host);
    try backend.append(io, &empty_host, "{}");
    try backend.save(io, &empty_host);

    var local = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container://localhost/a.json");
    defer local.deinit();
    try std.testing.expect(try backend.exists(io, &local));

    var upper = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container://LOCALHOST/a.json");
    defer upper.deinit();
    try std.testing.expect(try backend.exists(io, &upper));
}

test "container backend rejects a remote host" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var backend = mod.ContainerBackend.initRooted(allocator, "/tmp");
    defer backend.deinit();

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container://example.com/a.json");
    defer node.deinit();

    try std.testing.expectError(mod.StorageError.InvalidUrl, backend.exists(io, &node));
}

test "container backend treats every path component as a real directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.ContainerBackend.initRooted(allocator, temp.base);
    defer backend.deinit();

    // No leading component is reserved: the whole path hangs off the container,
    // including the name that used to select the base directory.
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container:///Application Support/Caches/a.json");
    defer node.deinit();
    try backend.open(io, &node);
    try backend.append(io, &node, "{}");
    try backend.save(io, &node);

    const resolved = try allocator.print("{s}/Application Support/Caches/a.json", .{temp.base});
    defer allocator.free(resolved);
    try std.Io.Dir.accessAbsolute(io, resolved, .{});
}

test "container backend resolves the percent-encoded spelling identically" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.ContainerBackend.initRooted(allocator, temp.base);
    defer backend.deinit();

    var encoded = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container:///app%20data/enc.json");
    defer encoded.deinit();
    try backend.open(io, &encoded);
    try backend.append(io, &encoded, "{}");
    try backend.save(io, &encoded);

    // The path is matched after decoding, so both spellings address one file.
    var raw = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container:///app data/enc.json");
    defer raw.deinit();
    try std.testing.expect(try backend.exists(io, &raw));
}

test "container backend stores a name holding a percent sign or a space as written" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.ContainerBackend.initRooted(allocator, temp.base);
    defer backend.deinit();

    // `%25` decodes to a literal `%`, which the resolved `file://` node must
    // escape again rather than read as the start of an escape.
    var node = try mod.Node.init(allocator, io, .{ .block = .empty }, "container:///100%25%20done/state.json");
    defer node.deinit();
    try backend.open(io, &node);
    try backend.append(io, &node, "{}");
    try backend.save(io, &node);
    try std.testing.expect(try backend.exists(io, &node));

    const path = try std.Io.Dir.path.join(allocator, &.{ temp.base, "100% done", "state.json" });
    defer allocator.free(path);
    try std.Io.Dir.cwd().access(io, path, .{});
}

test "container backend copies attributes back onto the container node" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.ContainerBackend.initRooted(allocator, temp.base);
    defer backend.deinit();

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container:///attrs.json");
    defer node.deinit();
    try backend.open(io, &node);
    try backend.append(io, &node, "{\"a\":1}");
    try backend.save(io, &node);

    try backend.fetchAttributes(io, &node);
    try std.testing.expectEqual(@as(?u64, 7), node.size);
    try std.testing.expectEqualStrings("application/json", node.content_type.?);
    try std.testing.expect(node.etag != null);
}

test "container backend enumerate yields file urls" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.ContainerBackend.initRooted(allocator, temp.base);
    defer backend.deinit();

    var asset = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container:///walk/one.json");
    defer asset.deinit();
    try backend.open(io, &asset);
    try backend.append(io, &asset, "{}");
    try backend.save(io, &asset);

    var directory = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container:///walk/");
    defer directory.deinit();
    var iterator = try backend.enumerate(io, &directory);
    defer iterator.close();

    const url = (try iterator.next()).?;
    // The container node resolves to a real path, so the walk reports `file://`.
    try std.testing.expect(std.mem.startsWith(u8, url, "file://"));
    try std.testing.expect(std.mem.endsWith(u8, url, "one.json"));
}

test "container backend lists children as container addresses" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();

    var backend = mod.ContainerBackend.initRooted(allocator, temp.base);
    defer backend.deinit();

    var nested = try mod.Node.init(allocator, io, .{ .block = .empty }, "container:///tree/branch/");
    defer nested.deinit();
    try backend.createDirectory(io, &nested, null);

    var tree = try mod.Node.init(allocator, io, .{ .block = .empty }, "container:///tree/");
    defer tree.deinit();
    var listing = try backend.list(io, &tree);
    defer listing.close();

    // Unlike `enumerate`, one level is addressed in the container's own terms, so
    // a node built from it stays confined.
    const url = (try listing.next()).?;
    try std.testing.expectEqualStrings("container://localhost/tree/branch/", url);
    try std.testing.expectEqual(@as(?[]const u8, null), try listing.next());
}

test "container backend refuses to remove the container or climb out of it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var backend = mod.ContainerBackend.initRooted(allocator, "/tmp/zigstorage-pinned");
    defer backend.deinit();

    for ([_][]const u8{ "container:///", "container:///../../tmp/", "container:///%2e%2e/elsewhere/" }) |text| {
        var node = try mod.Node.init(allocator, io, .{ .block = .empty }, text);
        defer node.deinit();
        try std.testing.expectError(mod.StorageError.InvalidUrl, backend.removeTree(io, &node));
    }
}

test "container backend confines the directory operations" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var backend = mod.ContainerBackend.initRooted(allocator, "/tmp/zigstorage-pinned");
    defer backend.deinit();

    // The same climb the byte operations refuse, refused before anything is created,
    // chmodded or read outside the container.
    var node = try mod.Node.init(allocator, io, .{ .block = .empty }, "container:///../../tmp/escaped/");
    defer node.deinit();
    try std.testing.expectError(mod.StorageError.InvalidUrl, backend.createDirectory(io, &node, 0o700));
    try std.testing.expectError(mod.StorageError.InvalidUrl, backend.setPermissions(io, &node, 0o700));
    try std.testing.expectError(mod.StorageError.InvalidUrl, backend.list(io, &node));
    try std.testing.expectError(mod.StorageError.InvalidUrl, backend.removeTemps(io, &node, .fromSeconds(0)));
}

test "container backend refuses to make or read a link" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var backend = mod.ContainerBackend.initRooted(allocator, "/tmp/zigstorage-pinned");
    defer backend.deinit();

    // Refused before the container is resolved or anything is touched on disk.
    var node = try mod.Node.init(allocator, io, .{ .block = .empty }, "container:///alias");
    defer node.deinit();
    try std.testing.expectError(mod.StorageError.Unsupported, backend.readLink(io, &node));
    try std.testing.expectError(mod.StorageError.Unsupported, backend.createLink(io, &node, "elsewhere"));
}

test "container backend derives the container directory from the environment" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var backend = mod.ContainerBackend.init(
        allocator,
        try fakeEnviron(&.{ "HOME=/home/tester", "XDG_DATA_HOME=/home/tester/.local/share" }),
    );
    defer backend.deinit();

    const base = try backend.containerDirectory(io);
    defer allocator.free(base);

    const prefix = if (mod.Platform.is_darwin)
        "/home/tester/Library/Application Support/"
    else
        "/home/tester/.local/share/";

    // The identifier is whatever names this test runner, so the assertion is that
    // one was appended rather than what it spells.
    try std.testing.expect(std.mem.startsWith(u8, base, prefix));
    try std.testing.expect(base.len > prefix.len);
}

test "container backend resolves a sandboxed home without a separate branch" {
    if (!mod.Platform.is_darwin) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // What a sandboxed macOS process is actually handed: `HOME` already inside the
    // sandbox container. The long form falls out of the one expression.
    var backend = mod.ContainerBackend.init(
        allocator,
        try fakeEnviron(&.{"HOME=/home/tester/Library/Containers/com.example.App/Data"}),
    );
    defer backend.deinit();

    const base = try backend.containerDirectory(io);
    defer allocator.free(base);

    try std.testing.expect(std.mem.startsWith(
        u8,
        base,
        "/home/tester/Library/Containers/com.example.App/Data/Library/Application Support/",
    ));
}

test "container backend names the container after the running executable" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var backend = mod.ContainerBackend.init(allocator, try fakeEnviron(&.{"HOME=/home/tester"}));
    defer backend.deinit();

    // A test runner is not a bundled application, so the executable name is what
    // the fallback produces — and it is resolved once and kept.
    const first = try backend.applicationIdentifier(io);
    try std.testing.expect(first.len > 0);
    try std.testing.expect(std.mem.findScalar(u8, first, '/') == null);
    try std.testing.expectEqual(first.ptr, (try backend.applicationIdentifier(io)).ptr);
}

test "container backend fails cleanly with no home in the environment" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var backend = mod.ContainerBackend.init(allocator, try fakeEnviron(&.{}));
    defer backend.deinit();

    try std.testing.expectError(mod.StorageError.InvalidUrl, backend.containerDirectory(io));
}

test "container backend opens files and resolves links inside the container, and refuses a way out" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    try scratch.tmp.dir.createDirPath(io, "box");
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "box/inside.txt", .data = "in" });
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "out" });
    try scratch.tmp.dir.symLink(io, "inside.txt", "box/alias", .{});
    try scratch.tmp.dir.symLink(io, "../outside.txt", "box/escape", .{});
    const box = try scratch.path("box");
    defer allocator.free(box);

    var alias = try mod.Node.init(allocator, io, .{ .block = .empty }, "container:///alias");
    defer alias.deinit();
    switch (alias.backend) {
        .container => |*container| try container.setRoot(io, box),
        else => unreachable,
    }
    var resolved = try alias.resolve();
    defer resolved.deinit();
    try std.testing.expectEqual(mod.Scheme.container, resolved.scheme());
    try std.testing.expectEqualStrings("inside.txt", resolved.path());

    var escape = try mod.Node.init(allocator, io, .{ .block = .empty }, "container:///escape");
    defer escape.deinit();
    switch (escape.backend) {
        .container => |*container| try container.setRoot(io, box),
        else => unreachable,
    }
    try std.testing.expectError(mod.StorageError.InvalidUrl, escape.resolve());

    var made = try mod.Node.init(allocator, io, .{ .block = .empty }, "container:///logs/new.log");
    defer made.deinit();
    switch (made.backend) {
        .container => |*container| try container.setRoot(io, box),
        else => unreachable,
    }
    const file = try made.openFile(.{ .mode = .append, .create = true });
    file.close(io);
    try std.testing.expect(try made.exists());

    var climb = try mod.Node.init(allocator, io, .{ .block = .empty }, "container:///../outside.txt");
    defer climb.deinit();
    switch (climb.backend) {
        .container => |*container| try container.setRoot(io, box),
        else => unreachable,
    }
    try std.testing.expectError(mod.StorageError.InvalidUrl, climb.openFile(.{}));
}

test "container backend resolves safely while its root is being replaced" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    try scratch.tmp.dir.createDirPath(io, "a");
    try scratch.tmp.dir.createDirPath(io, "b");
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "a/kept.txt", .data = "a" });
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "b/kept.txt", .data = "b" });
    const first = try scratch.path("a");
    defer allocator.free(first);
    const second = try scratch.path("b");
    defer allocator.free(second);

    var node = try mod.Node.init(allocator, io, .{ .block = .empty }, "container:///kept.txt");
    defer node.deinit();
    try node.backend.container.setRoot(io, first);

    // The shape of two FFI calls on one node, one carrying an override: the other
    // was resolving through the root this one replaces.
    const Worker = struct {
        const Self = @This();

        /// Asks repeatedly, counting any answer other than "there".
        ///
        /// - `target`: The node every task resolves through.
        /// - `misses`: Incremented for every wrong or failed answer.
        fn run(target: *mod.Node, misses: *std.atomic.Value(usize)) void {
            var index: usize = 0;
            while (index < 200) : (index += 1) {
                const present = target.exists() catch false;
                if (!present) {
                    _ = misses.fetchAdd(1, .monotonic);
                }
            }
        }
    };

    var misses: std.atomic.Value(usize) = .init(0);
    var group: std.Io.Group = .init;
    var workers: usize = 0;
    while (workers < 4) : (workers += 1) {
        group.concurrent(io, Worker.run, .{ &node, &misses }) catch Worker.run(&node, &misses);
    }
    var swaps: usize = 0;
    while (swaps < 400) : (swaps += 1) {
        const next = if (swaps % 2 == 0) second else first;
        try node.backend.container.setRoot(io, next);
    }
    group.await(io) catch group.cancel(io);

    try std.testing.expectEqual(@as(usize, 0), misses.load(.monotonic));
}

test "container backend keeps an unchanged root rather than replacing it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var backend = mod.ContainerBackend.init(allocator, .{ .block = .empty });
    defer backend.deinit();
    try backend.setRoot(io, "/tmp/zigstorage-same");
    const before = backend.root.?.ptr;
    try backend.setRoot(io, "/tmp/zigstorage-same");
    try std.testing.expectEqual(before, backend.root.?.ptr);
}

test "container backend refuses a link out of the container and a move into another" {
    if (mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var scratch = try mod.Scratch.init();
    defer scratch.deinit();
    try scratch.tmp.dir.createDirPath(io, "one");
    try scratch.tmp.dir.createDirPath(io, "two");
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "out" });
    try scratch.tmp.dir.writeFile(io, .{ .sub_path = "one/asset.txt", .data = "in" });
    try scratch.tmp.dir.symLink(io, "../outside.txt", "one/escape", .{});
    const one = try scratch.path("one");
    defer allocator.free(one);
    const two = try scratch.path("two");
    defer allocator.free(two);

    // Reading through a link that leads out was the hole: refused now, as
    // `resolveLinks` already refused naming it.
    var escape = try mod.Node.init(allocator, io, .{ .block = .empty }, "container:///escape");
    defer escape.deinit();
    try escape.backend.container.setRoot(io, one);
    try std.testing.expectError(mod.StorageError.InvalidUrl, escape.read(.all));

    // A destination configured with a different container is refused rather than
    // landing in the source's while its address names the other.
    var source = try mod.Node.init(allocator, io, .{ .block = .empty }, "container:///asset.txt");
    defer source.deinit();
    try source.backend.container.setRoot(io, one);
    var dest = try mod.Node.init(allocator, io, .{ .block = .empty }, "container:///moved.txt");
    defer dest.deinit();
    try dest.backend.container.setRoot(io, two);
    try std.testing.expectError(mod.StorageError.InvalidUrl, source.moveTo(&dest));
    const still = try scratch.tmp.dir.readFileAlloc(io, "one/asset.txt", allocator, .limited(64));
    defer allocator.free(still);
    try std.testing.expectEqualStrings("in", still);
}

test "container backend creates a new asset with the node's create mode" {
    if (comptime mod.Platform.is_windows) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try mod.Scratch.init();
    defer temp.deinit();
    var backend = mod.ContainerBackend.initRooted(allocator, temp.base);
    defer backend.deinit();

    var node = try mod.Node.init(allocator, io, .{ .block = .empty }, "container:///secret.zon");
    defer node.deinit();
    node.create_mode = 0o600;
    try backend.openExclusive(io, &node);
    try backend.append(io, &node, "secret");
    try backend.save(io, &node);

    const path = try temp.path("secret.zon");
    defer allocator.free(path);
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, stat.permissions.toMode()) & 0o7777);
}
