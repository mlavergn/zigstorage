const std = @import("std");
const log = std.log.scoped(.zigstorage_bundle_backend);
const mod = @import("module.zig");

/// The slice of CoreFoundation this backend needs.
///
/// `std` ships no CoreFoundation bindings, so these are hand-declared. Nothing
/// cross-checks them against the real framework headers — a wrong signature is a
/// runtime crash, not a compile error — so the set is kept as small as possible
/// and every `Create`/`Copy` result is released exactly once, per the Create Rule.
///
/// Only declared on Darwin; elsewhere the backend never reaches these.
const CoreFoundation = struct {
    const Self = @This();

    const Ref = *anyopaque;

    /// `kCFStringEncodingUTF8`.
    const utf8: u32 = 0x0800_0100;

    extern "c" fn CFRelease(cf: Ref) void;
    extern "c" fn CFStringCreateWithBytes(alloc: ?Ref, bytes: [*]const u8, num_bytes: c_long, encoding: u32, is_external_representation: bool) ?Ref;
    extern "c" fn CFURLCreateFromFileSystemRepresentation(alloc: ?Ref, buffer: [*]const u8, buf_len: c_long, is_directory: bool) ?Ref;
    extern "c" fn CFURLGetFileSystemRepresentation(url: Ref, resolve_against_base: bool, buffer: [*]u8, max_buf_len: c_long) bool;
    extern "c" fn CFBundleCreate(alloc: ?Ref, bundle_url: Ref) ?Ref;
    extern "c" fn CFBundleGetMainBundle() ?Ref;
    extern "c" fn CFBundleGetBundleWithIdentifier(bundle_id: Ref) ?Ref;
    extern "c" fn CFBundleCopyResourceURL(bundle: Ref, resource_name: Ref, resource_type: ?Ref, sub_dir_name: ?Ref) ?Ref;
};

/// A bundle resource address split the way `CFBundleCopyResourceURL` wants it.
const ResourceKey = struct {
    const Self = @This();

    /// The filename without its extension.
    name: []const u8,
    /// The extension, or null when the filename has none — `bundle:///incode`
    /// must look up a bare name rather than an empty extension.
    extension: ?[]const u8,
    /// The leading path components, or null when the resource sits at the root.
    subdirectory: ?[]const u8,

    /// Splits a decoded path into its lookup parts.
    ///
    /// `CFBundleCopyResourceURL` takes a name, an extension, and a subdirectory
    /// separately rather than a path, so an address has to be taken apart before
    /// bundle search can be asked about it.
    ///
    /// - `path`: The decoded resource path.
    /// - Returns: The parsed value, or null when the text names none.
    fn parse(path: []const u8) mod.StorageError!Self {
        if (path.len == 0) return mod.StorageError.InvalidUrl;

        const separator = std.mem.findScalarLast(u8, path, '/');
        const filename = if (separator) |index| path[index + 1 ..] else path;
        if (filename.len == 0) return mod.StorageError.InvalidUrl;

        const subdirectory = if (separator) |index| blk: {
            break :blk if (index == 0) null else path[0..index];
        } else null;

        const dot = std.mem.findScalarLast(u8, filename, '.');
        if (dot == null or dot.? == 0) {
            return .{ .name = filename, .extension = null, .subdirectory = subdirectory };
        }
        return .{
            .name = filename[0..dot.?],
            .extension = filename[dot.? + 1 ..],
            .subdirectory = subdirectory,
        };
    }
};

/// The bundle an address selected, and whether the selecting call owns it.
///
/// Carried together because ownership depends on which route the lookup took —
/// `CFBundleCreate` follows the Create Rule, the two lookups the Get Rule — and the
/// route cannot be re-derived afterwards: the override that decided it may have
/// changed in the meantime.
const SelectedBundle = struct {
    /// The selected bundle.
    bundle: *anyopaque,
    /// Whether the caller must release `bundle`.
    owned: bool,
};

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
        return .{ .allocator = allocator, .file = .init(allocator, .{ .block = .empty }) };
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
        return .{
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
            (if (copy) |next| std.mem.eql(u8, current, next) else false)
        else
            copy == null;
        if (unchanged) {
            self.path_lock.unlock(io);
            if (copy) |text| self.allocator.free(text);
            return;
        }
        const previous = if (self.owns_bundle_path) self.default_bundle_path else null;
        self.default_bundle_path = copy;
        self.owns_bundle_path = copy != null;
        self.path_lock.unlock(io);
        // No reader borrows the path, so the old one can go as soon as it is unseen.
        if (previous) |old| self.allocator.free(old);
    }

    /// Releases the backend, the file backend it forwards through, and any owned
    /// bundle override.
    ///
    /// The bundle's resources are not affected: they belong to the application on
    /// disk and outlive every backend that read them. Any path previously handed to
    /// `setDefaultBundlePath` is invalidated.
    pub fn deinit(self: *Self) void {
        if (self.owns_bundle_path) if (self.default_bundle_path) |old| self.allocator.free(old);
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
    pub fn availableSpace(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!?u64 {
        _ = .{ self, io, node };
        return null;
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
    pub fn save(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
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
        if (!mod.is_darwin) return Self.unavailable();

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
    /// Goes through `CFBundle` rather than scanning a directory so bundle search
    /// is the real thing — localisation, platform variants, and the flattening
    /// that makes a nested address findable at the resource root.
    ///
    /// - `io`: I/O implementation the override's lock waits through.
    /// - `node`: The address to resolve.
    /// - `buffer`: Where the resolved path is written.
    /// - Returns: The resolved path, written into `buffer`.
    fn resolve(self: *Self, io: std.Io, node: *mod.Node, buffer: []u8) mod.StorageError![]const u8 {
        // Uniform with the other rooted schemes. CoreFoundation resolves the lookup
        // rather than a join, so this is defence in depth rather than the only
        // guard — but a read-only escape is still an escape.
        if (!mod.FileBackend.isConfined(node.path())) {
            log.debug("{s}:{d} :: address escapes the bundle [{s}]", .{
                @src().file, @src().line, node.path(),
            });
            return mod.StorageError.InvalidUrl;
        }

        const key = try ResourceKey.parse(node.path());

        // Released on what this call actually took, never on a second look at the
        // override: one set meanwhile would turn a borrowed main bundle into one
        // this call released.
        const selected = try self.resolveBundle(io, node);
        defer if (selected.owned) CoreFoundation.CFRelease(selected.bundle);
        const bundle = selected.bundle;

        const name = try Self.string(key.name);
        defer CoreFoundation.CFRelease(name);

        var extension: ?CoreFoundation.Ref = null;
        defer if (extension) |value| CoreFoundation.CFRelease(value);
        if (key.extension) |text| extension = try Self.string(text);

        // The addressed subdirectory first, then a flat lookup at the resource
        // root — bundles often flatten resources, so a nested address still finds
        // a bare file, and only a miss on both is `NotFound`.
        var resource: ?CoreFoundation.Ref = null;
        if (key.subdirectory) |text| {
            const subdirectory = try Self.string(text);
            defer CoreFoundation.CFRelease(subdirectory);
            resource = CoreFoundation.CFBundleCopyResourceURL(bundle, name, extension, subdirectory);
        }
        if (resource == null) {
            resource = CoreFoundation.CFBundleCopyResourceURL(bundle, name, extension, null);
        }
        const url = resource orelse {
            log.debug("{s}:{d} :: resource not bundled [{s}]", .{
                @src().file, @src().line, node.path(),
            });
            return mod.StorageError.NotFound;
        };
        defer CoreFoundation.CFRelease(url);

        if (!CoreFoundation.CFURLGetFileSystemRepresentation(url, true, buffer.ptr, @intCast(buffer.len))) {
            log.debug("{s}:{d} :: resource path too long [{s}]", .{
                @src().file, @src().line, node.path(),
            });
            return mod.StorageError.Permanent;
        }
        return std.mem.sliceTo(buffer, 0);
    }

    /// Selects the bundle an address names.
    ///
    /// An empty or `localhost` host selects the default bundle — the override when one
    /// was set, otherwise the process's main bundle — and any other host is read as a
    /// bundle identifier and looked up among the loaded bundles. An identifier no
    /// loaded bundle carries is `InvalidUrl`, as is a default path that does not name
    /// a bundle, since neither can be resolved against.
    ///
    /// - `io`: I/O implementation the override's lock waits through.
    /// - `node`: The address whose host selects the bundle.
    /// - Returns: The selected bundle, and whether this call must release it.
    fn resolveBundle(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!SelectedBundle {
        if (Self.identifierHost(node)) |identifier| {
            const text = try Self.string(identifier);
            defer CoreFoundation.CFRelease(text);
            // The Get Rule: borrowed, never released.
            const found = CoreFoundation.CFBundleGetBundleWithIdentifier(text) orelse {
                log.debug("{s}:{d} :: no loaded bundle with identifier [{s}]", .{
                    @src().file, @src().line, identifier,
                });
                return mod.StorageError.InvalidUrl;
            };
            return .{ .bundle = found, .owned = false };
        }

        if (try self.bundlePathCopy(io)) |path| {
            defer self.allocator.free(path);
            const url = CoreFoundation.CFURLCreateFromFileSystemRepresentation(null, path.ptr, @intCast(path.len), true) orelse return mod.StorageError.InvalidUrl;
            defer CoreFoundation.CFRelease(url);
            // The Create Rule: owned, released by the caller.
            const created = CoreFoundation.CFBundleCreate(null, url) orelse {
                log.debug("{s}:{d} :: not a bundle [{s}]", .{ @src().file, @src().line, path });
                return mod.StorageError.InvalidUrl;
            };
            return .{ .bundle = created, .owned = true };
        }

        const main = CoreFoundation.CFBundleGetMainBundle() orelse return mod.StorageError.InvalidUrl;
        return .{ .bundle = main, .owned = false };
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
        if (std.ascii.eqlIgnoreCase(host, "localhost")) return null;
        return host;
    }

    /// Builds a CoreFoundation string from UTF-8 bytes.
    ///
    /// Every CoreFoundation call here takes strings rather than slices, so the
    /// conversion and its Create Rule obligation live in one place.
    ///
    /// - `text`: UTF-8 text to convert.
    /// - Returns: A CoreFoundation string; the caller must release it.
    fn string(text: []const u8) mod.StorageError!CoreFoundation.Ref {
        // CoreFoundation answers null for invalid UTF-8 and for exhausted memory
        // alike; checked first, so `bundle:///%FF.json` is the malformed address it
        // is rather than an allocation failure.
        if (!std.unicode.utf8ValidateSlice(text)) return mod.StorageError.InvalidUrl;
        return CoreFoundation.CFStringCreateWithBytes(null, text.ptr, @intCast(text.len), CoreFoundation.utf8, false) orelse mod.StorageError.OutOfMemory;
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

    /// Refuses an operation on a platform with no `CFBundle` to resolve against.
    ///
    /// Keeps the type its shape off Darwin so `Scheme.bundle` stays routable and
    /// the dispatch union stays exhaustive, rather than failing to link.
    /// - Returns: Always `Unsupported`.
    fn unavailable() mod.StorageError {
        log.debug("{s}:{d} :: bundle:// requires CoreFoundation", .{ @src().file, @src().line });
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
    if (!mod.is_darwin) return error.SkipZigTest;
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
    if (!mod.is_darwin) return error.SkipZigTest;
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
    if (!mod.is_darwin) return error.SkipZigTest;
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
    if (!mod.is_darwin) return error.SkipZigTest;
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
    if (!mod.is_darwin) return error.SkipZigTest;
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

    try mod.Conformance.runDirectoryUnsupported(mod.BundleBackend, &backend, allocator, std.testing.io, "bundle://");
    try mod.Conformance.runFileUnsupported(mod.BundleBackend, &backend, allocator, std.testing.io, "bundle://");
}

test "bundle backend rejects an unknown bundle identifier" {
    if (!mod.is_darwin) return error.SkipZigTest;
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
    if (!mod.is_darwin) return error.SkipZigTest;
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

test "resource key splits a bundle path" {
    const root = try ResourceKey.parse("Reference.json");
    try std.testing.expectEqualStrings("Reference", root.name);
    try std.testing.expectEqualStrings("json", root.extension.?);
    try std.testing.expectEqual(@as(?[]const u8, null), root.subdirectory);

    const nested = try ResourceKey.parse("Config/defaults.json");
    try std.testing.expectEqualStrings("defaults", nested.name);
    try std.testing.expectEqualStrings("json", nested.extension.?);
    try std.testing.expectEqualStrings("Config", nested.subdirectory.?);

    const bare = try ResourceKey.parse("incode");
    try std.testing.expectEqualStrings("incode", bare.name);
    try std.testing.expectEqual(@as(?[]const u8, null), bare.extension);

    const deep = try ResourceKey.parse("a/b/c.txt");
    try std.testing.expectEqualStrings("a/b", deep.subdirectory.?);
}

test "resource key rejects an empty path" {
    try std.testing.expectError(mod.StorageError.InvalidUrl, ResourceKey.parse(""));
    try std.testing.expectError(mod.StorageError.InvalidUrl, ResourceKey.parse("dir/"));
}

test "bundle backend reports an address that is not utf-8 as malformed" {
    if (!mod.is_darwin) return error.SkipZigTest;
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
