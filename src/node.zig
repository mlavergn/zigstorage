const std = @import("std");
const log = std.log.scoped(.zigstorage_node);
const mod = @import("module.zig");

/// A decoded URL component: the exact allocation to free, plus the subslice that
/// survived percent-decoding.
///
/// Decoding only ever shrinks, so one allocation backs both — keeping the buffer
/// alongside the text avoids a second allocation or a `realloc` that could move
/// the pointer out from under the slices `Node` hands out.
const DecodedComponent = struct {
    const Self = @This();

    /// The full allocation, as returned by the allocator.
    buffer: []u8,

    /// The decoded text, a prefix of `buffer`.
    text: []const u8,

    /// Decode `component`, allocating exactly once.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `component`: The URL component to decode.
    /// - Returns: A node owning its own copy of the URL.
    fn init(allocator: std.mem.Allocator, component: std.Uri.Component) std.mem.Allocator.Error!Self {
        const source = switch (component) {
            .raw, .percent_encoded => |string| string,
        };
        const buffer = try allocator.dupe(u8, source);
        const text: []const u8 = switch (component) {
            .raw => buffer,
            .percent_encoded => std.Uri.percentDecodeInPlace(buffer),
        };
        return .{ .buffer = buffer, .text = text };
    }

    /// Release the decoded component.
    ///
    /// - `allocator`: Allocator the value was taken from.
    fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.buffer);
    }
};

/// The central type of the library: a URL you operate on directly.
///
/// Everything drives from here. All twelve operations are methods on a node, which
/// owns the backend its scheme names and hands the work to it — so a caller states
/// an address and an operation, and never dispatches by scheme by hand. No other
/// type in the library carries a verb.
///
/// The URL *is* the identity: `Node` owns a copy of the URL text, and equality and
/// hashing are defined on it alone. Scheme, host, and path are read off the parsed
/// URL rather than hand-parsed; the mutable attributes (`size`, `content_type`,
/// `etag`, timestamps, `owner`) are filled in place by `fetchAttributes` or
/// `enumerate`, matching the Swift package's reference semantics.
///
/// The address is frozen at construction and there is no way to readdress a node:
/// the URL is the identity, so changing it would silently turn one node into a
/// different one while every reference kept pointing at it. Construction validates
/// only that a scheme is present — a scheme no backend owns parses fine and is
/// rejected on first use, so an unknown address is a usage error rather than a
/// construction error.
///
/// The backend is manufactured at `init` from the scheme and is private to the
/// node. For `file://`, `container://`, and `bundle://` that costs
/// nothing, because their state is the filesystem and every node sees the same one.
/// **`memory://` is different: its store lives in the instance, so two nodes at one
/// `memory://` address are two separate stores and neither sees the other's
/// assets.** That is deliberate — an address alone can never say which store owns
/// its bytes — but it means an in-memory asset is reachable only through the node
/// that wrote it.
pub const Node = struct {
    const Self = @This();

    // Identity
    allocator: std.mem.Allocator,
    /// I/O implementation every operation runs under.
    io: std.Io,
    /// The backend this node's scheme names, manufactured at `init` and owned.
    ///
    /// Null when no backend owns the scheme, which is how an unroutable address
    /// constructs fine and is rejected on first use.
    backend: ?mod.Backend,
    /// The URL text exactly as given — this value's whole identity, and fixed for
    /// its lifetime.
    url: []const u8,
    /// The parsed view of `url`; its components borrow from `url`.
    uri: std.Uri,
    /// Percent-decoded host, empty authority normalised away.
    host_component: ?DecodedComponent,
    /// Percent-decoded path, without its leading slash.
    path_component: DecodedComponent,

    // Attributes, populated in place by the backends
    size: ?u64 = null,
    content_type: ?[:0]const u8 = null,
    etag: ?[:0]const u8 = null,
    /// Creation time, Unix seconds. Always null for `file://` — `std.Io.File.Stat`
    /// exposes no creation time, a documented divergence from the Swift package.
    created: ?i64 = null,
    /// Last-modified time, Unix seconds.
    modified: ?i64 = null,
    owner: ?[:0]const u8 = null,

    /// A node addressing `url_text`, owning the backend its scheme names.
    ///
    /// Fails with `InvalidUrl` when the text is not a URL or carries no scheme; an
    /// unroutable scheme is accepted and rejected on use.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `io`: I/O implementation every operation runs under.
    /// - `environ`: Process environment, which `container://` resolves its base
    ///   directory from. Ignored by every other scheme.
    /// - `url_text`: The URL to address.
    /// - Returns: A node owning its own copy of the URL and its own backend.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, environ: std.process.Environ, url_text: []const u8) mod.StorageError!Self {
        const url = try allocator.dupe(u8, url_text);
        errdefer allocator.free(url);

        const uri = std.Uri.parse(url) catch {
            log.debug("{s}:{d} :: invalid url [{s}]", .{ @src().file, @src().line, url_text });
            return mod.StorageError.InvalidUrl;
        };
        if (uri.scheme.len == 0) {
            log.debug("{s}:{d} :: missing scheme [{s}]", .{ @src().file, @src().line, url_text });
            return mod.StorageError.InvalidUrl;
        }

        // An empty authority (`scheme:///path`) is not a container; normalise it to
        // null so `file://`, `memory://`, and a bare `container://` all agree.
        var host_component: ?DecodedComponent = null;
        if (uri.host) |raw_host| {
            var decoded = try DecodedComponent.init(allocator, raw_host);
            if (decoded.text.len == 0) {
                decoded.deinit(allocator);
            } else {
                host_component = decoded;
            }
        }
        errdefer if (host_component) |*component| component.deinit(allocator);

        var path_component = try DecodedComponent.init(allocator, uri.path);
        // The key within the container never carries the leading slash.
        if (std.mem.startsWith(u8, path_component.text, "/")) {
            path_component.text = path_component.text[1..];
        }

        // The scheme is what selects the backend, so it is read off the address
        // that was just parsed rather than asked for separately.
        const routed: ?mod.Backend = if (mod.Scheme.parse(uri.scheme)) |owner|
            Self.backendFor(allocator, environ, owner)
        else
            null;

        return .{
            .allocator = allocator,
            .io = io,
            .backend = routed,
            .url = url,
            .uri = uri,
            .host_component = host_component,
            .path_component = path_component,
        };
    }

    /// Release the backend, the URL, its decoded components, and any populated
    /// attributes.
    pub fn deinit(self: *Self) void {
        // Dropping an uncommitted session rather than committing it is the safe
        // default: a staged replacement was never promised to anyone.
        self.close();
        if (self.backend) |*backend| backend.deinit();
        self.clearAttributes();
        self.path_component.deinit(self.allocator);
        if (self.host_component) |*component| component.deinit(self.allocator);
        self.allocator.free(self.url);
    }

    /// Resolve which backend kind this address routes to.
    /// - Returns: The routable scheme, or null when no backend owns it.
    pub fn scheme(self: *const Self) ?mod.Scheme {
        return mod.Scheme.parse(self.uri.scheme);
    }

    /// The container within the scheme — a bucket, or `localhost` for the local
    /// backends. Null for an empty authority.
    /// - Returns: The container within the scheme, or null for an empty authority.
    pub fn host(self: *const Self) ?[]const u8 {
        const component = self.host_component orelse return null;
        return component.text;
    }

    /// The key within the container, percent-decoded and without a leading slash.
    /// - Returns: The key within the container, decoded and without a leading slash.
    pub fn path(self: *const Self) []const u8 {
        return self.path_component.text;
    }

    /// Whether this address denotes a directory rather than an asset.
    /// - Returns: Whether the address denotes a directory.
    pub fn isDirectory(self: *const Self) bool {
        return std.mem.endsWith(u8, self.path(), "/");
    }

    /// Infer a content type from the address alone.
    /// - Returns: The type the path extension implies, or
    ///   `application/octet-stream` when it implies none.
    pub fn inferredContentType(self: *const Self) []const u8 {
        return mod.Mime.forPath(self.path());
    }

    /// The caller's content type, falling back to the one implied by the URL. This
    /// is what a backend records when a session commits.
    /// - Returns: The caller's content type, or the one implied by the URL.
    pub fn effectiveContentType(self: *const Self) []const u8 {
        return self.content_type orelse self.inferredContentType();
    }

    /// Whether two addresses are the same. The URL is the whole identity.
    ///
    /// - `other`: The address to compare against.
    /// - Returns: Whether both address the same URL.
    pub fn eql(self: *const Self, other: *const Self) bool {
        return std.mem.eql(u8, self.url, other.url);
    }

    /// Hash of the identity, for keying a node by address.
    /// - Returns: A hash of the URL.
    pub fn hash(self: *const Self) u64 {
        return std.hash.Wyhash.hash(0, self.url);
    }

    /// Override the content type a commit records for this asset.
    ///
    /// Without one, the type is inferred from the path extension. Setting it is how
    /// a caller stores a body whose type the URL does not state — JSON under a
    /// `.dat` name, say. `value` need not outlive the call.
    ///
    /// - `value`: The new content type, or null to fall back to the URL's.
    pub fn setContentType(self: *Self, value: ?[]const u8) mod.StorageError!void {
        try self.replaceOwned(&self.content_type, value);
    }

    /// Record the entity tag a backend read for this asset.
    ///
    /// Part of the attribute snapshot rather than a caller-facing knob: backends
    /// call this while populating attributes, and nothing a caller sets here
    /// reaches the store. `value` need not outlive the call.
    ///
    /// - `value`: The observed entity tag, or null to clear.
    pub fn setEtag(self: *Self, value: ?[]const u8) mod.StorageError!void {
        try self.replaceOwned(&self.etag, value);
    }

    /// Record the owning account a backend read for this asset.
    ///
    /// Part of the attribute snapshot rather than a caller-facing knob: backends
    /// call this while populating attributes, and nothing a caller sets here
    /// reaches the store. `value` need not outlive the call.
    ///
    /// - `value`: The observed owner, or null to clear.
    pub fn setOwner(self: *Self, value: ?[]const u8) mod.StorageError!void {
        try self.replaceOwned(&self.owner, value);
    }

    /// Forget everything known about the stored asset, leaving every attribute
    /// unset.
    ///
    /// Attributes are a snapshot taken by the last `fetchAttributes` or
    /// `enumerate`, never a live view: a write through another node — or another
    /// process, for `file://` — leaves them stale with nothing to signal it.
    /// Clearing is how a caller says it no longer trusts them, so a reader sees
    /// "unknown" rather than a value that was true earlier.
    ///
    /// Invalidates any `content_type`, `etag`, or `owner` slice previously read
    /// from this node.
    pub fn clearAttributes(self: *Self) void {
        self.size = null;
        self.created = null;
        self.modified = null;
        if (self.content_type) |value| self.allocator.free(value);
        if (self.etag) |value| self.allocator.free(value);
        if (self.owner) |value| self.allocator.free(value);
        self.content_type = null;
        self.etag = null;
        self.owner = null;
    }

    // -------------------------------------------------------------------------
    // Operations
    //
    // Hosted here so a caller reads `node.read(.all)` — the address is the subject
    // of the sentence, and nothing else appears in it. Each dispatches to the
    // backend the node owns, which its scheme selected at `init`.

    /// Read up to `range` bytes. The result is owned by the caller and freed with
    /// the allocator this node was built with.
    ///
    /// - `range`: The byte range to read; defaults to the whole asset.
    /// - Returns: The bytes read, zero-based and owned by the caller.
    pub fn read(self: *Self, range: mod.Range) mod.StorageError![]u8 {
        const routed = try self.router();
        return switch (routed.*) {
            inline else => |*backend| backend.read(self.io, self, range),
        };
    }

    /// Stream up to `range` bytes into `writer`, without materialising a copy.
    ///
    /// - `writer`: Where the bytes are written.
    /// - `range`: The byte range to stream; defaults to the whole asset.
    pub fn streamTo(self: *Self, writer: *std.Io.Writer, range: mod.Range) mod.StorageError!void {
        const routed = try self.router();
        return switch (routed.*) {
            inline else => |*backend| backend.streamTo(self.io, self, writer, range),
        };
    }

    /// Begin replacing this asset's contents, staged until `save`.
    ///
    /// The staged contents start empty: this is a replacement, not an edit of what
    /// is already there, and the asset need not exist. `write`, `append`, and
    /// `truncate` build the new contents while the session is open, `read` keeps
    /// returning the previous ones, and `save` commits — atomically, so a reader
    /// sees the old contents or the new ones and never a partial asset.
    ///
    /// `close` ends the session without committing, as does `deinit`. Opening a
    /// second session on
    /// one node fails rather than silently discarding the first. `bundle://` reports
    /// `Unsupported`, being read-only.
    pub fn open(self: *Self) mod.StorageError!void {
        const routed = try self.router();
        return switch (routed.*) {
            inline else => |*backend| backend.open(self.io, self),
        };
    }

    /// End the write session without committing it, leaving the asset untouched.
    ///
    /// The counterpart to `save`, and not an error path: closing a session a caller
    /// decided not to keep is ordinary. Whatever was staged is discarded — nothing
    /// here can overwrite the asset. Does nothing when no session is open, so it is
    /// safe to call unconditionally, including while unwinding an error.
    ///
    /// **Blocks until any session operation already running on this node finishes**
    /// — otherwise it would discard the staged contents from under one. That makes
    /// it as slow as the operation it is waiting for, which for a large staged
    /// append is not instant.
    pub fn close(self: *Self) void {
        const routed = self.router() catch return;
        switch (routed.*) {
            inline else => |*backend| backend.close(self.io),
        }
    }

    /// Whether a replacement is staged and awaiting `save`.
    /// - Returns: Whether a session is open on this node.
    pub fn isOpen(self: *const Self) bool {
        const routed = &(self.backend orelse return false);
        return switch (routed.*) {
            inline else => |*backend| backend.isOpen(),
        };
    }

    /// Overwrite part of this asset, which must already exist.
    ///
    /// - `bytes`: The contents to lay down.
    /// - `offset`: Where the overwrite starts. Must be within the asset —
    ///   writing past the end fails rather than leaving a hole.
    /// - `length`: How much of `bytes` to use.
    pub fn write(self: *Self, bytes: []const u8, offset: u64, length: u64) mod.StorageError!void {
        const routed = try self.router();
        return switch (routed.*) {
            inline else => |*backend| backend.write(self.io, self, bytes, offset, length),
        };
    }

    /// Append to this asset, which must already exist.
    ///
    /// - `bytes`: The bytes to append.
    pub fn append(self: *Self, bytes: []const u8) mod.StorageError!void {
        const routed = try self.router();
        return switch (routed.*) {
            inline else => |*backend| backend.append(self.io, self, bytes),
        };
    }

    /// Shrink this asset. Never extends.
    ///
    /// - `length`: The size to shrink to.
    pub fn truncate(self: *Self, length: u64) mod.StorageError!void {
        const routed = try self.router();
        return switch (routed.*) {
            inline else => |*backend| backend.truncate(self.io, self, length),
        };
    }

    /// Commit a staged replacement, or make this asset durable when none is staged.
    ///
    /// **With a session open this is the commit point.** The staged contents become
    /// visible and durable together: a reader sees either the previous contents or
    /// the new ones, never a partial asset and never neither. The session ends
    /// either way, and a failure leaves the asset untouched, so a retry is safe.
    /// `close` is the other way to end one, and commits nothing.
    ///
    /// **With no session open** it writes nothing and only makes writes that already
    /// landed durable — the one way `write`, `append`, and `truncate` survive a
    /// crash, since they carry no durability option of their own. Batching several
    /// under one call pays a single device round trip rather than one per mutation,
    /// and the asset must already exist.
    ///
    /// `memory://` and `bundle://` succeed without acting when nothing is staged,
    /// since neither can hold a pending write, so a caller iterating mixed schemes
    /// never has to special-case them.
    pub fn save(self: *Self) mod.StorageError!void {
        const routed = try self.router();
        return switch (routed.*) {
            inline else => |*backend| backend.save(self.io, self),
        };
    }

    /// Open a walk over every asset beneath this address. The caller must `close`
    /// the returned iterator.
    ///
    /// - Returns: An open walk; the caller must close it.
    pub fn enumerate(self: *Self) mod.StorageError!mod.NodeIterator {
        const routed = try self.router();
        return switch (routed.*) {
            inline else => |*backend| backend.enumerate(self.io, self),
        };
    }

    /// Populate this node's attributes in place.
    ///
    pub fn fetchAttributes(self: *Self) mod.StorageError!void {
        const routed = try self.router();
        return switch (routed.*) {
            inline else => |*backend| backend.fetchAttributes(self.io, self),
        };
    }

    /// Delete this asset, failing if it is not there.
    ///
    pub fn remove(self: *Self) mod.StorageError!void {
        const routed = try self.router();
        return switch (routed.*) {
            inline else => |*backend| backend.remove(self.io, self),
        };
    }

    /// Whether anything exists at this address.
    ///
    /// - Returns: Whether anything exists at the address.
    pub fn exists(self: *Self) mod.StorageError!bool {
        const routed = try self.router();
        return switch (routed.*) {
            inline else => |*backend| backend.exists(self.io, self),
        };
    }

    /// Whether the asset is present but holds no bytes.
    ///
    /// The question `exists` cannot answer: a zero-length asset exists, so a caller
    /// deciding whether there is anything to read needs this rather than that.
    /// Fails with `NotFound` when nothing is there, which keeps "absent" and "empty"
    /// distinct instead of collapsing both to true.
    ///
    /// Populates this node's attributes on the way, since the size is what answers
    /// the question.
    ///
    /// - Returns: Whether the asset is present and zero-length.
    pub fn isEmpty(self: *Self) mod.StorageError!bool {
        try self.fetchAttributes();
        return (self.size orelse 0) == 0;
    }

    /// Build the backend that owns a scheme.
    ///
    /// The whole of the scheme-to-backend mapping: a scheme cannot be added without
    /// being handled here as well as at every dispatch site.
    ///
    /// - `allocator`: Allocator the backend draws from.
    /// - `environ`: Process environment, which `container://` resolves its base
    ///   directory from. Ignored by every other scheme.
    /// - `owner`: The scheme whose backend is wanted.
    /// - Returns: The backend owning the scheme; the caller must deinit it.
    fn backendFor(allocator: std.mem.Allocator, environ: std.process.Environ, owner: mod.Scheme) mod.Backend {
        // Named `owner` rather than `scheme`: Zig forbids a parameter shadowing a
        // container-level declaration, and this type has a `scheme` method.
        return switch (owner) {
            .file => .{ .file = .init(allocator) },
            .memory => .{ .memory = .init(allocator) },
            .container => .{ .container = .init(allocator, environ) },
            .bundle => .{ .bundle = .init(allocator) },
        };
    }

    /// The backend this node's scheme names.
    ///
    /// Returns a pointer, never a copy: a backend holds live state — `memory://`
    /// keeps its whole store inline — so operating on a copy would apply writes to
    /// a temporary and lose them.
    ///
    /// - Returns: The node's backend, or `InvalidUrl` when no backend owns the
    ///   scheme.
    fn router(self: *Self) mod.StorageError!*mod.Backend {
        if (self.backend) |*backend| return backend;
        log.debug("{s}:{d} :: no backend for [{s}]", .{ @src().file, @src().line, self.url });
        return mod.StorageError.InvalidUrl;
    }

    /// Replace an owned optional string with a copy of `value`. The previous value
    /// survives if the copy cannot be made.
    ///
    /// - `field`: The attribute field to replace.
    /// - `value`: The replacement text, or null to clear.
    fn replaceOwned(self: *Self, field: *?[:0]const u8, value: ?[]const u8) mod.StorageError!void {
        const replacement: ?[:0]const u8 = if (value) |text| try self.allocator.dupeZ(u8, text) else null;
        if (field.*) |old| self.allocator.free(old);
        field.* = replacement;
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "node decomposes an empty-authority url" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///a/b.json");
    defer node.deinit();

    try std.testing.expectEqual(mod.Scheme.memory, node.scheme().?);
    try std.testing.expectEqual(@as(?[]const u8, null), node.host());
    try std.testing.expectEqualStrings("a/b.json", node.path());
    try std.testing.expect(!node.isDirectory());
}

test "node exposes a host when the authority is present" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container://localhost/Application%20Support/app.json");
    defer node.deinit();

    try std.testing.expectEqualStrings("localhost", node.host().?);
    try std.testing.expectEqualStrings("Application Support/app.json", node.path());
}

test "node recognises a directory by its trailing slash" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///a/b/");
    defer node.deinit();

    try std.testing.expect(node.isDirectory());
    try std.testing.expectEqualStrings("a/b/", node.path());
}

test "node rejects a url without a scheme" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(mod.StorageError.InvalidUrl, mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "/tmp/plain/path"));
    try std.testing.expectError(mod.StorageError.InvalidUrl, mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, ""));
}

test "node accepts an unroutable scheme but reports no backend" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "s3://bucket/key");
    defer node.deinit();

    try std.testing.expectEqual(@as(?mod.Scheme, null), node.scheme());
    try std.testing.expectEqualStrings("bucket", node.host().?);
    try std.testing.expectEqualStrings("key", node.path());
}

test "node infers content type from the path" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "file:///tmp/data.json");
    defer node.deinit();

    try std.testing.expectEqualStrings("application/json", node.inferredContentType());
    try std.testing.expectEqualStrings("application/json", node.effectiveContentType());

    try node.setContentType("text/plain");
    try std.testing.expectEqualStrings("text/plain", node.effectiveContentType());
}

test "node attributes round-trip and clear" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///a.bin");
    defer node.deinit();

    node.size = 42;
    node.modified = 1_700_000_000;
    try node.setEtag("7");
    try node.setOwner("mlavergn");

    try std.testing.expectEqual(@as(?u64, 42), node.size);
    try std.testing.expectEqualStrings("7", node.etag.?);
    try std.testing.expectEqualStrings("mlavergn", node.owner.?);

    node.clearAttributes();
    try std.testing.expectEqual(@as(?u64, null), node.size);
    try std.testing.expectEqual(@as(?[]const u8, null), node.etag);
    try std.testing.expectEqual(@as(?[]const u8, null), node.owner);
}

test "node replacing an attribute frees the previous value" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///a.bin");
    defer node.deinit();

    try node.setEtag("first");
    try node.setEtag("second");
    try std.testing.expectEqualStrings("second", node.etag.?);

    try node.setEtag(null);
    try std.testing.expectEqual(@as(?[]const u8, null), node.etag);
}

test "a node builds the backend its scheme names" {
    const allocator = std.testing.allocator;

    var memory = mod.Node.backendFor(allocator, .{ .block = .empty }, .memory);
    defer memory.deinit();
    try std.testing.expect(memory == .memory);

    var file = mod.Node.backendFor(allocator, .{ .block = .empty }, .file);
    defer file.deinit();
    try std.testing.expect(file == .file);

    var container = mod.Node.backendFor(allocator, .{ .block = .empty }, .container);
    defer container.deinit();
    try std.testing.expect(container == .container);

    var bundle = mod.Node.backendFor(allocator, .{ .block = .empty }, .bundle);
    defer bundle.deinit();
    try std.testing.expect(bundle == .bundle);
}

test "each node's memory backend is its own store" {
    const allocator = std.testing.allocator;

    // A node owns its backend, so two nodes at one `memory://` address are two
    // separate stores. Deliberate: the bytes live in the instance, and nothing
    // about an address says which instance owns them.
    var writer = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///isolated.bin");
    defer writer.deinit();
    try writer.open();
    try writer.append("{}");
    try writer.save();

    var reader = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///isolated.bin");
    defer reader.deinit();
    try std.testing.expect(!try reader.exists());
}

test "isEmpty separates an empty asset from a missing one" {
    const allocator = std.testing.allocator;

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///empty.bin");
    defer node.deinit();

    // Absent is not empty: the two must stay distinguishable.
    try std.testing.expectError(mod.StorageError.NotFound, node.isEmpty());

    try node.open();
    try node.save();
    try std.testing.expect(try node.isEmpty());
    try std.testing.expect(try node.exists());

    try node.append("x");
    try std.testing.expect(!try node.isEmpty());
}

test "node identity is the url" {
    const allocator = std.testing.allocator;
    var one = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///a.bin");
    defer one.deinit();
    var same = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///a.bin");
    defer same.deinit();
    var other = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///b.bin");
    defer other.deinit();

    try std.testing.expect(one.eql(&same));
    try std.testing.expect(!one.eql(&other));
    try std.testing.expectEqual(one.hash(), same.hash());
}

test "node owns its url text" {
    const allocator = std.testing.allocator;
    var buffer: [32]u8 = undefined;
    const borrowed = try std.fmt.bufPrint(&buffer, "memory:///{s}", .{"scratch.bin"});

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, borrowed);
    defer node.deinit();

    // Scribble over the caller's buffer; the node must be unaffected.
    @memset(&buffer, 'x');
    try std.testing.expectEqualStrings("memory:///scratch.bin", node.url);
    try std.testing.expectEqualStrings("scratch.bin", node.path());
}

// The Swift package documents that keys with URL-hostile characters cannot
// round-trip byte-for-byte through `Foundation.URL`. These characterise how
// `std.Uri` behaves for the same inputs, so any divergence is visible rather than
// discovered by a caller.

test "url characterisation: percent-encoded space decodes" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///with%20space.json");
    defer node.deinit();

    try std.testing.expectEqualStrings("with space.json", node.path());
    try std.testing.expectEqualStrings("memory:///with%20space.json", node.url);
}

test "url characterisation: percent-encoded unicode decodes to utf-8" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///caf%C3%A9.json");
    defer node.deinit();

    try std.testing.expectEqualStrings("café.json", node.path());
}

test "url characterisation: a bare percent survives undecoded" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///100%.json");
    defer node.deinit();

    // `%.` is not a valid escape, so decoding leaves it alone rather than failing.
    try std.testing.expectEqualStrings("100%.json", node.path());
}

test "url characterisation: a raw space is accepted verbatim" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///raw space.json");
    defer node.deinit();

    // `std.Uri` is more permissive than `Foundation.URL`: a raw space survives
    // parsing untouched, so the Swift package's "URL-hostile keys cannot
    // round-trip byte-for-byte" caveat does not carry over.
    try std.testing.expectEqualStrings("raw space.json", node.path());
    try std.testing.expectEqualStrings("memory:///raw space.json", node.url);
}

test "url characterisation: encoded and raw spellings are distinct identities" {
    const allocator = std.testing.allocator;
    var encoded = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///with%20space.json");
    defer encoded.deinit();
    var raw = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "memory:///with space.json");
    defer raw.deinit();

    // They address the same decoded key but are different URLs, so they are
    // different nodes. Identity is the URL, exactly as in the Swift package,
    // which means a caller that mixes spellings gets two separate assets.
    try std.testing.expectEqualStrings(encoded.path(), raw.path());
    try std.testing.expect(!encoded.eql(&raw));
}
