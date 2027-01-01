const std = @import("std");
const log = std.log.scoped(.zigstorage_bundle_backend);
const mod = @import("module.zig");

/// The `bundle://` backend: bundled resources, resolved through `CFBundle`.
///
/// Recreates `Bundle.url(forResource:withExtension:subdirectory:)`, so resolution
/// honours the bundle's real search behaviour rather than approximating it with a
/// directory scan. A nested address falls back to a flat lookup at the resource
/// root, because bundles often flatten resources.
///
/// **Read-only**, because a bundle is immutable at runtime: reads resolve a real
/// `file://` node and forward to the file backend, and every mutation reports
/// `Unsupported`.
///
/// **Darwin only.** Elsewhere the type keeps its shape and every operation
/// reports `Unsupported`, so `Scheme.bundle` stays routable and the dispatch
/// union stays exhaustive rather than failing to link.
pub const BundleBackend = struct {
    const Self = @This();

    /// The scheme this backend owns.
    pub const scheme: mod.Scheme = .bundle;

    /// Upper bound on a resolved resource path.
    const path_max: usize = 4096;

    allocator: std.mem.Allocator,
    /// The file backend reads are forwarded to.
    ///
    /// Owned by value rather than borrowed. A file backend holds nothing unique —
    /// its temp-file counter is process-wide — so a private one costs a word and
    /// removes the interior pointer that a borrow would need, along with every way
    /// that pointer could go stale when this value is moved or returned.
    file: mod.FileBackend,
    /// Overrides the bundle used for an empty or `localhost` host — the test seam
    /// matching Swift's `init(bundle:)`, a filesystem path to a bundle directory
    /// rather than a live `CFBundleRef`, so it stays plain data.
    default_bundle_path: ?[]const u8 = null,
    /// Whether `default_bundle_path` was allocated here and must be freed.
    owns_bundle_path: bool = false,
    /// Guards `default_bundle_path` and `owns_bundle_path`, and nothing else.
    ///
    /// A per-call override is written onto this backend while an earlier call on
    /// the same node may still be resolving through it, so a reader takes its own
    /// copy under this lock rather than borrowing. Held for a copy and never across
    /// an `Io` operation or a CoreFoundation call.
    path_lock: std.Io.Mutex = .init,

    /// Creates a backend that resolves against the process's main bundle.
    ///
    /// The main bundle is what a shipped application reads its own resources
    /// from, so it is the default an address with no host means.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - Returns: The initialised value.
    pub fn init(allocator: std.mem.Allocator) Self {
        // No environment: a bundle resolves absolute paths through CoreFoundation,
        // so there is no home for a `~` to name here.
        return Self{ .allocator = allocator, .file = .init(allocator, .{ .block = .empty }) };
    }

    /// Creates a backend whose default bundle is the one at `path`.
    ///
    /// The test seam: a fixture bundle can be addressed without the test process
    /// itself being a bundled application.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `path`: The path to inspect.
    /// - Returns: The initialised value.
    pub fn initWithBundle(allocator: std.mem.Allocator, path: []const u8) Self {
        return Self{
            .allocator = allocator,
            .file = .init(allocator, .{ .block = .empty }),
            .default_bundle_path = path,
        };
    }

    /// Replaces the bundle an empty or `localhost` host resolves against, or
    /// returns to the main bundle.
    ///
    /// The override lasts until it is replaced again, and `path` need not outlive
    /// the call. An operation already resolving through the previous path is
    /// unaffected.
    ///
    /// - `io`: I/O implementation the lock waits through.
    /// - `path`: Filesystem path to the bundle directory, or null for the main bundle.
    pub fn setDefaultBundlePath(self: *Self, io: std.Io, path: ?[]const u8) mod.StorageError!void {
        // Copied so the value outlives the caller's buffer, which for the FFI is a
        // C string that may be freed the moment the submitting call returns.
        const copy = if (path) |text| try self.allocator.dupe(u8, text) else null;
        self.path_lock.lockUncancelable(io);
        // The FFI states the override on every call, so an unchanged one is the
        // common case and costs no swap.
        const unchanged = if (self.default_bundle_path) |current|
            copy != null and std.mem.eql(u8, current, copy.?)
        else
            copy == null;
        if (unchanged) {
            self.path_lock.unlock(io);
            if (copy) |text| {
                self.allocator.free(text);
            }
            return;
        }
        const previous = if (self.owns_bundle_path) self.default_bundle_path else null;
        self.default_bundle_path = copy;
        self.owns_bundle_path = copy != null;
        self.path_lock.unlock(io);
        // No reader borrows the path, so the old one can go as soon as it is unseen.
        if (previous) |old| {
            self.allocator.free(old);
        }
    }

    /// Releases the backend, the file backend it forwards through, and any owned
    /// bundle override.
    ///
    /// The bundle's resources are not affected: they belong to the application on
    /// disk and outlive every backend that read them. Any path previously handed to
    /// `setDefaultBundlePath` is invalidated.
    pub fn deinit(self: *Self) void {
        if (self.owns_bundle_path) {
            if (self.default_bundle_path) |old| {
                self.allocator.free(old);
            }
        }
        self.owns_bundle_path = false;
        self.default_bundle_path = null;
        self.file.deinit();
    }

    /// Reads up to `range` bytes of the bundled resource.
    ///
    /// Resolves through bundle search and then hands the work to the file backend,
    /// so a bundled resource reads exactly like any other file once found.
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

    /// Writes up to `range` bytes of the bundled resource into `sink`.
    ///
    /// Streams for the same reason as every other backend: a bundled asset can be
    /// large, and nothing should have to hold it whole to hand it out.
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

    /// Refuses to begin a replacement, which a bundle can never satisfy.
    ///
    /// A bundle is shipped inside the application and read-only at runtime, so
    /// there is nothing a mutation could mean here. It reports rather than
    /// silently succeeding, which is what lets a caller iterate mixed schemes and
    /// still learn that this one cannot take a write.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset a caller tried to replace.
    pub fn open(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        _ = .{ self, io, node };
        return Self.readOnly("open");
    }

    /// Does nothing: a bundle can never hold a staged replacement.
    ///
    /// Succeeds rather than refusing, so a caller can close unconditionally while
    /// unwinding without first asking which scheme it holds.
    ///
    /// - `io`: I/O implementation the operation runs under.
    pub fn close(self: *Self, io: std.Io) void {
        _ = .{ self, io };
    }

    /// Always false: a bundle can never hold a staged replacement.
    ///
    /// `open` is refused, so no session can exist to report.
    /// - Returns: Whether a session is open.
    pub fn isOpen(self: *const Self) bool {
        _ = self;
        return false;
    }

    /// Refuses to overwrite bytes, which a bundle can never satisfy.
    ///
    /// A bundle is shipped inside the application and read-only at runtime, so
    /// there is nothing a mutation could mean here. It reports rather than
    /// silently succeeding, which is what lets a caller iterate mixed schemes and
    /// still learn that this one cannot take a write.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to overwrite.
    /// - `bytes`: The contents to lay down.
    /// - `offset`: Where the overwrite starts.
    /// - `length`: How much of `bytes` to use.
    pub fn write(self: *Self, io: std.Io, node: *mod.Node, bytes: []const u8, offset: u64, length: u64) mod.StorageError!void {
        _ = .{ self, io, node, bytes, offset, length };
        return Self.readOnly("write");
    }

    /// Refuses to extend an asset, which a bundle can never satisfy.
    ///
    /// A bundle is shipped inside the application and read-only at runtime, so
    /// there is nothing a mutation could mean here. It reports rather than
    /// silently succeeding, which is what lets a caller iterate mixed schemes and
    /// still learn that this one cannot take a write.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to extend.
    /// - `bytes`: The bytes to append.
    pub fn append(self: *Self, io: std.Io, node: *mod.Node, bytes: []const u8) mod.StorageError!void {
        _ = .{ self, io, node, bytes };
        return Self.readOnly("append");
    }

    /// Refuses to shrink an asset, which a bundle can never satisfy.
    ///
    /// A bundle is shipped inside the application and read-only at runtime, so
    /// there is nothing a mutation could mean here. It reports rather than
    /// silently succeeding, which is what lets a caller iterate mixed schemes and
    /// still learn that this one cannot take a write.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to shrink.
    /// - `length`: The size to shrink to.
    pub fn truncate(self: *Self, io: std.Io, node: *mod.Node, length: u64) mod.StorageError!void {
        _ = .{ self, io, node, length };
        return Self.readOnly("truncate");
    }

    /// Refuses to delete a resource, which a bundle can never satisfy.
    ///
    /// A bundle is shipped inside the application and read-only at runtime, so
    /// there is nothing a mutation could mean here. It reports rather than
    /// silently succeeding, which is what lets a caller iterate mixed schemes and
    /// still learn that this one cannot take a write.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to delete.
    pub fn remove(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        _ = .{ self, io, node };
        return Self.readOnly("remove");
    }

    /// Refuses to move a bundled resource.
    ///
    /// A bundle ships with the application and is read-only, so relocating one of
    /// its resources is not a thing the medium can do — the same answer every other
    /// mutation gets here.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The resource that would move.
    /// - `dest`: Where it would move to.
    /// - Returns: Always fails with `Unsupported`.
    pub fn move(self: *Self, io: std.Io, node: *mod.Node, dest: *mod.Node) mod.StorageError![]u8 {
        _ = .{ self, io, node, dest };
        return Self.readOnly("move");
    }

    /// Refuses to create a directory inside a bundle.
    ///
    /// A bundle is read-only at runtime, so this gets the answer every other
    /// mutation gets here.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory that would be created.
    /// - `mode`: The mode it would have taken.
    pub fn createDirectory(self: *Self, io: std.Io, node: *mod.Node, mode: ?u32) mod.StorageError!void {
        _ = .{ self, io, node, mode };
        return Self.readOnly("createDirectory");
    }

    /// Refuses to change the mode of a bundled resource.
    ///
    /// A bundle ships inside the application; changing a resource's mode is a
    /// mutation like any other, and gets the same answer.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The resource whose mode would change.
    /// - `mode`: The mode it would have taken.
    pub fn setPermissions(self: *Self, io: std.Io, node: *mod.Node, mode: u32) mod.StorageError!void {
        _ = .{ self, io, node, mode };
        return Self.readOnly("setPermissions");
    }

    /// Refuses to remove a tree from a bundle.
    ///
    /// A bundle is read-only at runtime, so this gets the answer every other
    /// mutation gets here.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory that would be removed.
    pub fn removeTree(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        _ = .{ self, io, node };
        return Self.readOnly("removeTree");
    }

    /// Refuses a raw file handle: bundle:// has no file behind an address.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address asked about.
    /// - `options`: The mode asked for.
    /// - Returns: `Unsupported`, always.
    pub fn openFile(self: *Self, io: std.Io, node: *mod.Node, options: mod.OpenFileOptions) mod.StorageError!std.Io.File {
        _ = .{ self, io, options };
        log.debug("{s}:{d} :: bundle has no file to open [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Refuses an exclusive session: bundle:// keeps no lock.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address asked about.
    /// - Returns: `Unsupported`, always.
    pub fn openExclusive(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        _ = .{ self, io };
        log.debug("{s}:{d} :: bundle has no exclusive session [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Refuses reading a link: bundle:// has no symbolic links.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address asked about.
    /// - Returns: `Unsupported`, always.
    pub fn readLink(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!?[]u8 {
        _ = .{ self, io };
        log.debug("{s}:{d} :: bundle has no links [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Refuses making a link: bundle:// has no symbolic links.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address asked about.
    /// - `target`: The target asked for.
    /// - Returns: `Unsupported`, always.
    pub fn createLink(self: *Self, io: std.Io, node: *mod.Node, target: []const u8) mod.StorageError!void {
        _ = .{ self, io, target };
        log.debug("{s}:{d} :: bundle has no links [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Refuses link resolution: bundle:// has no symbolic links.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address asked about.
    /// - Returns: `Unsupported`, always.
    pub fn resolveLinks(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError![]u8 {
        _ = .{ self, io };
        log.debug("{s}:{d} :: bundle has no links to resolve [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Reports no available space: bundle:// has no volume to measure.
    ///
    /// A bundle is read-only, so there is nothing a caller could create in it and
    /// no space to ask about.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The address asked about.
    /// - Returns: Null, always, for unknown.
    pub fn availableSpace(self: *Self, io: std.Io, node: *mod.Node) error{}!?u64 {
        _ = .{ self, io, node };
        return null;
    }

    /// Refuses to sweep temp files: a bundle is read-only, so no session ever
    /// staged one.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory that would be swept.
    /// - `older_than`: Unused.
    /// - Returns: Always fails with `Unsupported`.
    pub fn removeTemps(self: *Self, io: std.Io, node: *mod.Node, older_than: std.Io.Duration) mod.StorageError!usize {
        _ = .{ self, io, older_than };
        log.debug("{s}:{d} :: bundle cannot remove temps [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Refuses to list a bundle directory.
    ///
    /// Bundle search flattens nested addresses onto the resource root, so one level
    /// of a bundle is not something the medium answers for without inventing the
    /// hierarchy; `enumerate` walks what a lookup resolved to instead.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory whose children would be listed.
    /// - Returns: Always fails with `Unsupported`.
    pub fn list(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!mod.NodeIterator {
        _ = .{ self, io };
        log.debug("{s}:{d} :: bundle cannot list [{s}]", .{ @src().file, @src().line, node.urlString() });
        return mod.StorageError.Unsupported;
    }

    /// Succeeds without acting: a bundle can hold nothing to commit.
    ///
    /// On the same terms as `memory://` — a bundle is immutable at runtime, so no
    /// write can ever be pending and the request is trivially satisfied. Nothing is
    /// resolved, because nothing about the answer depends on it. That keeps a caller
    /// iterating mixed schemes from special-casing `bundle://`.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The resource the request names.
    pub fn save(self: *Self, io: std.Io, node: *mod.Node) error{}!void {
        _ = .{ self, io, node };
    }

    /// Walks a bundle subdirectory, yielding `file://` URLs.
    ///
    /// The walk runs over the real directory the bundle resolved to, so the
    /// addresses it yields are the ones that name those files.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory whose contents are walked.
    /// - Returns: An open walk; the caller must close it.
    pub fn enumerate(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!mod.NodeIterator {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.enumerate(io, &resolved);
    }

    /// Populates the passed `bundle://` node from the resolved resource.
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
        node.size = resolved.size;
        node.created = resolved.created;
        node.modified = resolved.modified;
        try node.setContentType(resolved.content_type);
        try node.setEtag(resolved.etag);
        try node.setOwner(resolved.owner);
    }

    /// Reports whether the resource is bundled.
    ///
    /// Bundle search fails rather than returning nothing when a resource is absent, so
    /// that failure is turned back into the answer the question wants: a miss is
    /// `false` rather than an error. Every other failure — an unloadable bundle, an
    /// unreadable resource — is still reported, and off Darwin the whole scheme is
    /// `Unsupported`.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset or directory to test for.
    /// - Returns: Whether anything exists at the address.
    pub fn exists(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!bool {
        var resolved = self.fileNode(io, node) catch |err| switch (err) {
            mod.StorageError.NotFound => return false,
            else => return err,
        };
        defer resolved.deinit();
        return self.file.exists(io, &resolved);
    }

    /// Resolves a bundle address to the `file://` node addressing the same resource.
    ///
    /// A throwaway carrier for the resolved path: the file backend this one owns
    /// does the work, so the backend the carrier builds for itself is never used.
    ///
    /// - `io`: I/O implementation the resolved node carries.
    /// - `node`: The `bundle://` address to resolve.
    /// - Returns: The resolved `file://` node; the caller must deinit it.
    fn fileNode(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!mod.Node {
        var buffer: [Self.path_max]u8 = undefined;
        const resolved = try self.resolve(io, node, &buffer);

        // Escaped as `initPath` escapes a path: the resolved path is a real
        // filesystem name, and a `%` or space in it is not a URL escape.
        var url: std.Io.Writer.Allocating = .init(self.allocator);
        defer url.deinit();
        mod.NodeUrl.writeFileUrl(&url.writer, resolved, std.mem.endsWith(u8, resolved, "/")) catch return mod.StorageError.OutOfMemory;
        // The resolved node is an address carrier for `self.file`, which does the
        // work; the backend it builds for itself is an empty struct and unused.
        return mod.Node.init(self.allocator, io, .{ .block = .empty }, url.written());
    }

    /// Resolves a bundle address to a filesystem path written into `buffer`.
    ///
    /// The address's host selects the bundle — `localhost` the default, anything
    /// else a bundle identifier — and the platform does the lookup, which off
    /// Darwin is `Unsupported`.
    ///
    /// - `io`: I/O implementation the override's lock waits through.
    /// - `node`: The address to resolve.
    /// - `buffer`: Where the resolved path is written.
    /// - Returns: The resolved path, written into `buffer`.
    fn resolve(self: *Self, io: std.Io, node: *mod.Node, buffer: []u8) mod.StorageError![]const u8 {
        // A copy, so a per-call override replacing it meanwhile cannot free the
        // path out from under the lookup.
        const bundle_path = try self.bundlePathCopy(io);
        defer if (bundle_path) |path| {
            self.allocator.free(path);
        };
        return mod.Platform.bundleResource(Self.identifierHost(node), bundle_path, node.path(), buffer);
    }

    /// Copies the default-bundle override, or reports there is none.
    ///
    /// - `io`: I/O implementation the lock waits through.
    /// - Returns: The override path, owned by the caller, or null for the main bundle.
    fn bundlePathCopy(self: *Self, io: std.Io) mod.StorageError!?[]const u8 {
        self.path_lock.lockUncancelable(io);
        defer self.path_lock.unlock(io);
        const path = self.default_bundle_path orelse return null;
        return try self.allocator.dupe(u8, path);
    }

    /// Reports the host when it names a bundle identifier rather than the default.
    ///
    /// The authority is how one address reaches a framework's bundle instead of
    /// the application's, so `localhost` and an empty host have to mean "mine".
    ///
    /// - `node`: The address whose host is inspected.
    /// - Returns: The host when it names a bundle identifier, else null.
    fn identifierHost(node: *mod.Node) ?[]const u8 {
        const host = node.host();
        if (std.ascii.eqlIgnoreCase(host, "localhost")) {
            return null;
        }
        return host;
    }

    /// Refuses a mutation, which a bundle can never satisfy.
    ///
    /// One refusal for all five mutations, so they cannot drift into reporting
    /// different errors for the same reason.
    ///
    /// - `operation`: Name of the rejected operation, for the diagnostic.
    /// - Returns: Always `Unsupported`.
    fn readOnly(operation: []const u8) mod.StorageError {
        log.debug("{s}:{d} :: bundle is read-only [{s}]", .{ @src().file, @src().line, operation });
        return mod.StorageError.Unsupported;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

/// Locates the committed fixture bundle the bundle tests read from.
///
/// Addressed absolutely, from the source root the build passes in, so the tests do
/// not depend on the working directory the test runner happens to use. Fails only
/// when the path cannot be allocated.
///
/// - `allocator`: Allocator the path is taken from.
/// - Returns: The fixture bundle's path, owned by the caller.
fn fixtureBundle(allocator: std.mem.Allocator) ![]const u8 {
    return allocator.print("{s}/Tests/Fixtures/Sample.bundle", .{mod.build_options.source_root});
}

test "bundle backend resolves a root resource" {
    if (!mod.Platform.is_darwin) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try fixtureBundle(allocator);
    defer allocator.free(fixture);

    var file = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer file.deinit();
    var backend = mod.BundleBackend.initWithBundle(allocator, fixture);
    defer backend.deinit();

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "bundle:///Reference.json");
    defer node.deinit();

    const bytes = try backend.read(io, &node, .all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("{\"name\":\"reference\"}", bytes);
}

test "bundle backend resolves a subdirectory resource" {
    if (!mod.Platform.is_darwin) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try fixtureBundle(allocator);
    defer allocator.free(fixture);

    var file = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer file.deinit();
    var backend = mod.BundleBackend.initWithBundle(allocator, fixture);
    defer backend.deinit();

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "bundle:///Config/defaults.json");
    defer node.deinit();

    const bytes = try backend.read(io, &node, .all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("{\"theme\":\"dark\"}", bytes);
}

test "bundle backend falls back from a subdirectory to a flat lookup" {
    if (!mod.Platform.is_darwin) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try fixtureBundle(allocator);
    defer allocator.free(fixture);

    var file = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer file.deinit();
    var backend = mod.BundleBackend.initWithBundle(allocator, fixture);
    defer backend.deinit();

    // `Reference.json` lives at the resource root, not under `Nested/`; the
    // flat-lookup fallback is what still finds it.
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "bundle:///Nested/Reference.json");
    defer node.deinit();

    const bytes = try backend.read(io, &node, .all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("{\"name\":\"reference\"}", bytes);
}

test "bundle backend resolves a resource with no extension" {
    if (!mod.Platform.is_darwin) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try fixtureBundle(allocator);
    defer allocator.free(fixture);

    var file = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer file.deinit();
    var backend = mod.BundleBackend.initWithBundle(allocator, fixture);
    defer backend.deinit();

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "bundle:///incode");
    defer node.deinit();

    const bytes = try backend.read(io, &node, .all);
    defer allocator.free(bytes);
    try std.testing.expectEqualStrings("no extension here", bytes);
}

test "bundle backend reports a missing resource as not found" {
    if (!mod.Platform.is_darwin) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try fixtureBundle(allocator);
    defer allocator.free(fixture);

    var file = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer file.deinit();
    var backend = mod.BundleBackend.initWithBundle(allocator, fixture);
    defer backend.deinit();

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "bundle:///Absent.json");
    defer node.deinit();

    try std.testing.expectError(mod.StorageError.NotFound, backend.read(io, &node, .all));
    try std.testing.expect(!try backend.exists(io, &node));
}

test "bundle backend rejects every mutation" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var file = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer file.deinit();
    var backend = mod.BundleBackend.init(allocator);
    defer backend.deinit();

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "bundle:///Reference.json");
    defer node.deinit();

    try std.testing.expectError(mod.StorageError.Unsupported, backend.open(io, &node));
    try std.testing.expectError(mod.StorageError.Unsupported, backend.write(io, &node, "x", 0, mod.Range.unlimited));
    try std.testing.expectError(mod.StorageError.Unsupported, backend.append(io, &node, "x"));
    try std.testing.expectError(mod.StorageError.Unsupported, backend.truncate(io, &node, 0));
    try std.testing.expectError(mod.StorageError.Unsupported, backend.remove(io, &node));
    try std.testing.expectError(mod.StorageError.Unsupported, backend.move(io, &node, &node));
}

test "bundle backend refuses the directory operations" {
    const allocator = std.testing.allocator;

    var backend = mod.BundleBackend.init(allocator);
    defer backend.deinit();

    try mod.BackendConformance.runDirectoryUnsupported(mod.BundleBackend, &backend, allocator, std.testing.io, "bundle://");
    try mod.BackendConformance.runFileUnsupported(mod.BundleBackend, &backend, allocator, std.testing.io, "bundle://");
}

test "bundle backend rejects an unknown bundle identifier" {
    if (!mod.Platform.is_darwin) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var file = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer file.deinit();
    var backend = mod.BundleBackend.init(allocator);
    defer backend.deinit();

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "bundle://com.example.nothing/Reference.json");
    defer node.deinit();

    try std.testing.expectError(mod.StorageError.InvalidUrl, backend.read(io, &node, .all));
}

test "bundle backend populates attributes from the resolved resource" {
    if (!mod.Platform.is_darwin) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try fixtureBundle(allocator);
    defer allocator.free(fixture);

    var file = mod.FileBackend.init(allocator, .{ .block = .empty });
    defer file.deinit();
    var backend = mod.BundleBackend.initWithBundle(allocator, fixture);
    defer backend.deinit();

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "bundle:///Reference.json");
    defer node.deinit();

    try backend.fetchAttributes(io, &node);
    try std.testing.expectEqual(@as(?u64, 20), node.size);
    try std.testing.expectEqualStrings("application/json", node.content_type.?);
}

test "bundle backend reports an address that is not utf-8 as malformed" {
    if (!mod.Platform.is_darwin) {
        return error.SkipZigTest;
    }
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const fixture = try fixtureBundle(allocator);
    defer allocator.free(fixture);
    var backend = mod.BundleBackend.initWithBundle(allocator, fixture);
    defer backend.deinit();

    // Decodes to a lone 0xFF, which CoreFoundation refuses — once reported as
    // running out of memory.
    var node = try mod.Node.init(allocator, io, .{ .block = .empty }, "bundle:///%FF.json");
    defer node.deinit();
    try std.testing.expectError(mod.StorageError.InvalidUrl, backend.read(io, &node, .all));
}
