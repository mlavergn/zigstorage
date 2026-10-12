const std = @import("std");
const log = std.log.scoped(.zigstorage_container_backend);
const mod = @import("module.zig");

/// The slice of CoreFoundation this backend needs to read the main bundle's
/// identifier.
///
/// `std` ships no CoreFoundation bindings, so these are hand-declared. Nothing
/// cross-checks them against the real framework headers — a wrong signature is a
/// runtime crash, not a compile error — so the set is kept as small as possible.
/// Both calls follow the Get Rule and hand back unowned references, so nothing
/// here is released.
///
/// Declared separately from `BundleBackend`'s set rather than shared: the two
/// overlap on one function, and a hand-declared binding is safest kept beside
/// the single call that depends on its signature.
///
/// Only declared on Darwin; elsewhere the backend never reaches these.
const CoreFoundation = struct {
    const Ref = *anyopaque;

    /// `kCFStringEncodingUTF8`.
    const utf8: u32 = 0x0800_0100;

    extern "c" fn CFBundleGetMainBundle() ?Ref;
    extern "c" fn CFBundleGetIdentifier(bundle: Ref) ?Ref;
    extern "c" fn CFStringGetCString(string: Ref, buffer: [*]u8, buffer_size: c_long, encoding: u32) bool;
};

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

    /// Upper bound on a bundle identifier, which is a reverse-DNS name.
    const identifier_max: usize = 512;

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
        return .{ .allocator = allocator, .environ = environ, .file = .init(allocator, environ) };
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
        return .{
            .allocator = allocator,
            .environ = .{ .block = .empty },
            // No environment: an override names the directory outright, so nothing
            // here has one to resolve.
            .file = .init(allocator, .{ .block = .empty }),
            .root = root,
        };
    }

    /// Replaces the container directory this backend resolves against.
    ///
    /// `path` becomes the container outright, so no identifier is appended beneath
    /// it. The override lasts until it is replaced again, so it holds across a
    /// session's `open`, appends, and `save`. `path` need not outlive the call.
    ///
    /// - `path`: The container directory to resolve against.
    pub fn setRoot(self: *Self, path: []const u8) mod.StorageError!void {
        // Copied so the value outlives the caller's buffer, which for the FFI is a
        // C string that may be freed the moment the submitting call returns.
        const copy = try self.allocator.dupe(u8, path);
        if (self.owns_root) if (self.root) |old| self.allocator.free(old);
        self.root = copy;
        self.owns_root = true;
    }

    /// Releases the backend, the file backend it forwards through, the resolved
    /// identifier, and any owned container-directory override.
    ///
    /// The container's contents are untouched: they live in the filesystem and outlive
    /// every backend that reached them. Any path previously handed to `setRoot` is
    /// invalidated, and the cached application identifier is discarded, so a later
    /// backend resolves it again.
    pub fn deinit(self: *Self) void {
        if (self.identifier) |old| self.allocator.free(old);
        self.identifier = null;
        if (self.owns_root) if (self.root) |old| self.allocator.free(old);
        self.owns_root = false;
        self.root = null;
        self.file.deinit();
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

    /// Writes up to `range` bytes of the resolved asset into `writer`.
    ///
    /// Resolves the address and hands the work to the file backend, which is the
    /// whole of what this scheme adds: the directory is derived rather than
    /// spelled, and everything below it is an ordinary file operation.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to stream.
    /// - `writer`: Where the bytes are written.
    /// - `range`: The byte range to stream; defaults to the whole asset.
    pub fn streamTo(self: *Self, io: std.Io, node: *mod.Node, writer: *std.Io.Writer, range: mod.Range) mod.StorageError!void {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.streamTo(io, &resolved, writer, range);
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
        var resolved = try self.fileNode(io, node);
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
        if (dest.scheme() != .container) return mod.StorageError.InvalidUrl;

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
        var resolved = try self.fileNode(io, node);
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
        defer if (self.root == null) self.allocator.free(base);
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
    /// - `node`: The `container://` or `bundle://` address to resolve.
    /// - Returns: The resolved `file://` node; the caller must deinit it.
    fn fileNode(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!mod.Node {
        const resolved = try self.resolve(io, node);
        defer self.allocator.free(resolved);

        // Escaped as `initPath` escapes a path: the resolved path is a real
        // filesystem name, and a `%` or space in it is not a URL escape.
        var url: std.Io.Writer.Allocating = .init(self.allocator);
        defer url.deinit();
        mod.NodeUrl.writeFileUrl(&url.writer, resolved, std.mem.endsWith(u8, resolved, "/")) catch return mod.StorageError.OutOfMemory;
        // The resolved node is an address carrier for `self.file`, which does the
        // work; the backend it builds for itself is an empty struct and unused.
        return mod.Node.init(self.allocator, io, .{ .block = .empty }, url.written());
    }

    /// Maps a container address to a real filesystem path.
    ///
    /// The whole of the scheme: everything above is forwarding, and this is where
    /// a spelled-nowhere directory becomes a real one.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address to resolve.
    /// - Returns: The resolved path, owned by the caller.
    fn resolve(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError![]const u8 {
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
        defer if (self.root == null) self.allocator.free(base);

        // The whole path is relative to the container, which names no directory of
        // its own, so an empty path addresses the container itself.
        if (path.len == 0) return self.allocator.dupe(u8, base);
        return self.allocator.print("{s}/{s}", .{ base, path });
    }

    /// Resolves the directory this application's container addresses sit beneath.
    ///
    /// Derived rather than configured, so one URL resolves correctly on every
    /// platform and two applications can never write the same path.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - Returns: The container directory, owned by the caller unless it is the borrowed override.
    fn containerDirectory(self: *Self, io: std.Io) mod.StorageError![]const u8 {
        if (self.root) |root| return root;

        const name = try self.applicationIdentifier(io);

        // The layout beneath the user's home is an OS invariant, not
        // configuration, so it is a constant per platform. On a sandboxed macOS
        // process `HOME` already points inside the sandbox container, which is what
        // resolves these addresses there with no separate branch.
        if (mod.is_windows) {
            if (self.environmentValue("APPDATA")) |appdata| {
                defer self.allocator.free(appdata);
                return self.allocator.print("{s}\\{s}", .{ appdata, name });
            }
            const profile = self.environmentValue("USERPROFILE") orelse return Self.missingHome();
            defer self.allocator.free(profile);
            return self.allocator.print("{s}\\AppData\\Roaming\\{s}", .{ profile, name });
        }

        if (mod.is_darwin) {
            const home = self.environmentValue("HOME") orelse return Self.missingHome();
            defer self.allocator.free(home);
            return self.allocator.print("{s}/Library/Application Support/{s}", .{ home, name });
        }

        // Linux and the rest follow the XDG base-directory layout.
        if (self.environmentValue("XDG_DATA_HOME")) |data_home| {
            defer self.allocator.free(data_home);
            return self.allocator.print("{s}/{s}", .{ data_home, name });
        }
        const home = self.environmentValue("HOME") orelse return Self.missingHome();
        defer self.allocator.free(home);
        return self.allocator.print("{s}/.local/share/{s}", .{ home, name });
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
        if (self.identifier) |cached| return cached;

        // Resolved once and kept: it cannot change while the process runs, and both
        // sources cost more than the string does.
        var buffer: [Self.path_max]u8 = undefined;
        const resolved = Self.mainBundleIdentifier(&buffer) orelse try Self.executableName(io, &buffer);
        if (resolved.len == 0) return Self.missingIdentifier();

        const owned = try self.allocator.dupe(u8, resolved);
        self.identifier = owned;
        return owned;
    }

    /// Reads the main bundle's identifier into `buffer`.
    ///
    /// The preferred name for the container directory, because it is the identity the
    /// platform already assigns a shipped application. Answers null rather than
    /// failing whenever there is nothing to read — off Darwin, in a process with no
    /// bundle, in a bundle declaring no identifier, or when the identifier does not
    /// fit — so the caller falls through to the executable name.
    ///
    /// - `buffer`: Where the identifier is written.
    /// - Returns: The identifier, written into `buffer`, or null when there is none.
    fn mainBundleIdentifier(buffer: []u8) ?[]const u8 {
        if (!mod.is_darwin) return null;

        const bundle = CoreFoundation.CFBundleGetMainBundle() orelse return null;
        const identifier = CoreFoundation.CFBundleGetIdentifier(bundle) orelse return null;
        const size = @min(buffer.len, Self.identifier_max);
        if (!CoreFoundation.CFStringGetCString(identifier, buffer.ptr, @intCast(size), CoreFoundation.utf8)) {
            return null;
        }
        const text = std.mem.sliceTo(buffer, 0);
        return if (text.len == 0) null else text;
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

        const name = std.Io.Dir.path.basename(buffer[0..length]);
        // A directory called `app.exe` reads as a mistake; every other platform
        // already has a bare name.
        if (mod.is_windows and std.ascii.endsWithIgnoreCase(name, ".exe")) {
            return name[0 .. name.len - ".exe".len];
        }
        return name;
    }

    /// Reads an environment value, or reports that it is not usefully set.
    ///
    /// Empty and unset are one answer here, because a variable set to nothing
    /// names no directory any more than an absent one does.
    ///
    /// - `key`: The environment variable name.
    /// - Returns: The value, owned by the caller, or null when unset or empty.
    fn environmentValue(self: *Self, key: []const u8) ?[]const u8 {
        return mod.FileBackend.environmentValue(self.allocator, self.environ, key);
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

/// A throwaway directory, removed on `deinit`.
const TempDirectory = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,

    /// Creates a uniquely named throwaway directory.
    ///
    /// Randomly named rather than derived from the label alone, because the suite
    /// runs in parallel: two cases sharing a directory would delete each other's
    /// assets, and that failure reads as a bug in the backend rather than in the
    /// fixture.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `io`: I/O implementation the operation runs under.
    /// - `label`: Name fragment, so parallel tests do not collide.
    /// - Returns: The initialised value.
    fn init(allocator: std.mem.Allocator, io: std.Io, label: []const u8) !Self {
        var seed: [8]u8 = undefined;
        io.random(&seed);
        const path = try allocator.print("/tmp/zigstorage-{s}-{x}", .{
            label,
            std.mem.readInt(u64, &seed, .little),
        });
        errdefer allocator.free(path);
        try std.Io.Dir.cwd().createDirPath(io, path);
        return .{ .allocator = allocator, .io = io, .path = path };
    }

    /// Removes the directory and everything under it.
    ///
    /// A failure here is logged rather than raised: the directory is under the
    /// system temp root, so a leaked one is untidy rather than harmful, and
    /// failing the teardown would mask whatever the test was actually asserting.
    fn deinit(self: *Self) void {
        std.Io.Dir.cwd().deleteTree(self.io, self.path) catch |err| {
            log.warn("{s}:{d} :: leaked temp dir [{t}]", .{ @src().file, @src().line, err });
        };
        self.allocator.free(self.path);
    }
};

/// Builds a stand-in environment for the resolution tests.
///
/// Lets container resolution be tested without reading the real environment or
/// touching the developer's home directory, which is what keeps the cases hermetic.
/// The entries are comptime-known, so the environment borrows them rather than
/// owning anything.
///
/// - `entries`: Environment entries, NUL-terminated.
/// - Returns: A stand-in environment.
fn fakeEnviron(comptime entries: [:null]const ?[*:0]const u8) std.process.Environ {
    return .{ .block = .{ .slice = entries } };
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

    var temp = try TempDirectory.init(allocator, io, "container");
    defer temp.deinit();

    var backend = mod.ContainerBackend.initRooted(allocator, temp.path);
    defer backend.deinit();

    try mod.Conformance.runAll(
        mod.ContainerBackend,
        &backend,
        allocator,
        io,
        "container://",
    );
}

test "container backend accepts an empty host and localhost" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try TempDirectory.init(allocator, io, "container-host");
    defer temp.deinit();

    var backend = mod.ContainerBackend.initRooted(allocator, temp.path);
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

    var temp = try TempDirectory.init(allocator, io, "container-nested");
    defer temp.deinit();

    var backend = mod.ContainerBackend.initRooted(allocator, temp.path);
    defer backend.deinit();

    // No leading component is reserved: the whole path hangs off the container,
    // including the name that used to select the base directory.
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container:///Application Support/Caches/a.json");
    defer node.deinit();
    try backend.open(io, &node);
    try backend.append(io, &node, "{}");
    try backend.save(io, &node);

    const resolved = try allocator.print("{s}/Application Support/Caches/a.json", .{temp.path});
    defer allocator.free(resolved);
    try std.Io.Dir.accessAbsolute(io, resolved, .{});
}

test "container backend resolves the percent-encoded spelling identically" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try TempDirectory.init(allocator, io, "container-encoded");
    defer temp.deinit();

    var backend = mod.ContainerBackend.initRooted(allocator, temp.path);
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

    var temp = try TempDirectory.init(allocator, io, "container-literal");
    defer temp.deinit();

    var backend = mod.ContainerBackend.initRooted(allocator, temp.path);
    defer backend.deinit();

    // `%25` decodes to a literal `%`, which the resolved `file://` node must
    // escape again rather than read as the start of an escape.
    var node = try mod.Node.init(allocator, io, .{ .block = .empty }, "container:///100%25%20done/state.json");
    defer node.deinit();
    try backend.open(io, &node);
    try backend.append(io, &node, "{}");
    try backend.save(io, &node);
    try std.testing.expect(try backend.exists(io, &node));

    const path = try std.Io.Dir.path.join(allocator, &.{ temp.path, "100% done", "state.json" });
    defer allocator.free(path);
    try std.Io.Dir.cwd().access(io, path, .{});
}

test "container backend copies attributes back onto the container node" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try TempDirectory.init(allocator, io, "container-attrs");
    defer temp.deinit();

    var backend = mod.ContainerBackend.initRooted(allocator, temp.path);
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

    var temp = try TempDirectory.init(allocator, io, "container-walk");
    defer temp.deinit();

    var backend = mod.ContainerBackend.initRooted(allocator, temp.path);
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

    var temp = try TempDirectory.init(allocator, io, "container-list");
    defer temp.deinit();

    var backend = mod.ContainerBackend.initRooted(allocator, temp.path);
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
}

test "container backend derives the container directory from the environment" {
    if (mod.is_windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var backend = mod.ContainerBackend.init(
        allocator,
        fakeEnviron(&.{ "HOME=/home/tester", "XDG_DATA_HOME=/home/tester/.local/share" }),
    );
    defer backend.deinit();

    const base = try backend.containerDirectory(io);
    defer allocator.free(base);

    const prefix = if (mod.is_darwin)
        "/home/tester/Library/Application Support/"
    else
        "/home/tester/.local/share/";

    // The identifier is whatever names this test runner, so the assertion is that
    // one was appended rather than what it spells.
    try std.testing.expect(std.mem.startsWith(u8, base, prefix));
    try std.testing.expect(base.len > prefix.len);
}

test "container backend resolves a sandboxed home without a separate branch" {
    if (!mod.is_darwin) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    // What a sandboxed macOS process is actually handed: `HOME` already inside the
    // sandbox container. The long form falls out of the one expression.
    var backend = mod.ContainerBackend.init(
        allocator,
        fakeEnviron(&.{"HOME=/home/tester/Library/Containers/com.example.App/Data"}),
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

    var backend = mod.ContainerBackend.init(allocator, fakeEnviron(&.{"HOME=/home/tester"}));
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

    var backend = mod.ContainerBackend.init(allocator, fakeEnviron(&.{}));
    defer backend.deinit();

    try std.testing.expectError(mod.StorageError.InvalidUrl, backend.containerDirectory(io));
}

test "container backend opens files and resolves links inside the container, and refuses a way out" {
    if (mod.is_windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "box");
    try tmp.dir.writeFile(io, .{ .sub_path = "box/inside.txt", .data = "in" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "out" });
    try tmp.dir.symLink(io, "inside.txt", "box/alias", .{});
    try tmp.dir.symLink(io, "../outside.txt", "box/escape", .{});
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    const box = try std.Io.Dir.path.join(allocator, &.{ base, "box" });
    defer allocator.free(box);

    var alias = try mod.Node.init(allocator, io, .{ .block = .empty }, "container:///alias");
    defer alias.deinit();
    switch (alias.backend) {
        .container => |*container| try container.setRoot(box),
        else => unreachable,
    }
    var resolved = try alias.resolve();
    defer resolved.deinit();
    try std.testing.expectEqual(mod.Scheme.container, resolved.scheme());
    try std.testing.expectEqualStrings("inside.txt", resolved.path());

    var escape = try mod.Node.init(allocator, io, .{ .block = .empty }, "container:///escape");
    defer escape.deinit();
    switch (escape.backend) {
        .container => |*container| try container.setRoot(box),
        else => unreachable,
    }
    try std.testing.expectError(mod.StorageError.InvalidUrl, escape.resolve());

    var made = try mod.Node.init(allocator, io, .{ .block = .empty }, "container:///logs/new.log");
    defer made.deinit();
    switch (made.backend) {
        .container => |*container| try container.setRoot(box),
        else => unreachable,
    }
    const file = try made.openFile(.{ .mode = .append, .create = true });
    file.close(io);
    try std.testing.expect(try made.exists());

    var climb = try mod.Node.init(allocator, io, .{ .block = .empty }, "container:///../outside.txt");
    defer climb.deinit();
    switch (climb.backend) {
        .container => |*container| try container.setRoot(box),
        else => unreachable,
    }
    try std.testing.expectError(mod.StorageError.InvalidUrl, climb.openFile(.{}));
}
