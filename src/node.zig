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

/// An address in the storage layer, and the value every operation is performed on.
///
/// The URL *is* the identity: `Node` owns a copy of the URL text, and equality and
/// hashing are defined on it alone. Scheme, host, and path are read off the parsed
/// URL rather than hand-parsed; the mutable attributes (`size`, `content_type`,
/// `etag`, timestamps, `owner`) are filled in place by `fetchAttributes` or
/// `enumerate`, matching the Swift package's reference semantics.
///
/// Construction validates only that a scheme is present. A scheme no backend owns
/// parses fine and is rejected on first use — deliberately, so an unknown address
/// is a usage error rather than a construction error.
pub const Node = struct {
    const Self = @This();

    // Identity
    allocator: std.mem.Allocator,
    /// The URL text exactly as given — this value's whole identity.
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

    /// A node for `url_text`. Fails with `InvalidUrl` when the text is not a URL
    /// or carries no scheme; an unroutable scheme is accepted and rejected on use.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `url_text`: The URL to address.
    /// - Returns: A node owning its own copy of the URL.
    pub fn init(allocator: std.mem.Allocator, url_text: []const u8) mod.StorageError!Self {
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

        return .{
            .allocator = allocator,
            .url = url,
            .uri = uri,
            .host_component = host_component,
            .path_component = path_component,
        };
    }

    /// Release the URL, its decoded components, and any populated attributes.
    pub fn deinit(self: *Self) void {
        self.clearAttributes();
        self.path_component.deinit(self.allocator);
        if (self.host_component) |*component| component.deinit(self.allocator);
        self.allocator.free(self.url);
    }

    /// The scheme text, lowercase-insensitive as written in the URL.
    /// - Returns: The scheme exactly as written in the URL.
    pub fn schemeText(self: *const Self) []const u8 {
        return self.uri.scheme;
    }

    /// The routable scheme, or null when no backend owns it.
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
        return std.mem.endsWith(u8, self.path_component.text, "/");
    }

    /// The content type implied by the path extension, defaulting to
    /// `application/octet-stream`.
    /// - Returns: The content type implied by the path extension.
    pub fn inferredContentType(self: *const Self) []const u8 {
        return mod.Mime.forPath(self.path_component.text);
    }

    /// The caller's content type, falling back to the one implied by the URL. This
    /// is what a backend stores on `create`.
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

    /// Replace the content type, taking a copy.
    ///
    /// - `value`: The new content type, or null to clear.
    pub fn setContentType(self: *Self, value: ?[]const u8) mod.StorageError!void {
        try self.replaceOwned(&self.content_type, value);
    }

    /// Replace the entity tag, taking a copy.
    ///
    /// - `value`: The new entity tag, or null to clear.
    pub fn setEtag(self: *Self, value: ?[]const u8) mod.StorageError!void {
        try self.replaceOwned(&self.etag, value);
    }

    /// Replace the owning account, taking a copy.
    ///
    /// - `value`: The new owner, or null to clear.
    pub fn setOwner(self: *Self, value: ?[]const u8) mod.StorageError!void {
        try self.replaceOwned(&self.owner, value);
    }

    /// Drop every populated attribute, freeing the owned strings.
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
    var node = try mod.Node.init(allocator, "memory:///a/b.json");
    defer node.deinit();

    try std.testing.expectEqual(mod.Scheme.memory, node.scheme().?);
    try std.testing.expectEqual(@as(?[]const u8, null), node.host());
    try std.testing.expectEqualStrings("a/b.json", node.path());
    try std.testing.expect(!node.isDirectory());
}

test "node exposes a host when the authority is present" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, "container://localhost/Application%20Support/app.json");
    defer node.deinit();

    try std.testing.expectEqualStrings("localhost", node.host().?);
    try std.testing.expectEqualStrings("Application Support/app.json", node.path());
}

test "node recognises a directory by its trailing slash" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, "memory:///a/b/");
    defer node.deinit();

    try std.testing.expect(node.isDirectory());
    try std.testing.expectEqualStrings("a/b/", node.path());
}

test "node rejects a url without a scheme" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(mod.StorageError.InvalidUrl, mod.Node.init(allocator, "/tmp/plain/path"));
    try std.testing.expectError(mod.StorageError.InvalidUrl, mod.Node.init(allocator, ""));
}

test "node accepts an unroutable scheme but reports no backend" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, "s3://bucket/key");
    defer node.deinit();

    try std.testing.expectEqual(@as(?mod.Scheme, null), node.scheme());
    try std.testing.expectEqualStrings("s3", node.schemeText());
    try std.testing.expectEqualStrings("bucket", node.host().?);
    try std.testing.expectEqualStrings("key", node.path());
}

test "node infers content type from the path" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, "file:///tmp/data.json");
    defer node.deinit();

    try std.testing.expectEqualStrings("application/json", node.inferredContentType());
    try std.testing.expectEqualStrings("application/json", node.effectiveContentType());

    try node.setContentType("text/plain");
    try std.testing.expectEqualStrings("text/plain", node.effectiveContentType());
}

test "node attributes round-trip and clear" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, "memory:///a.bin");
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
    var node = try mod.Node.init(allocator, "memory:///a.bin");
    defer node.deinit();

    try node.setEtag("first");
    try node.setEtag("second");
    try std.testing.expectEqualStrings("second", node.etag.?);

    try node.setEtag(null);
    try std.testing.expectEqual(@as(?[]const u8, null), node.etag);
}

test "node identity is the url" {
    const allocator = std.testing.allocator;
    var one = try mod.Node.init(allocator, "memory:///a.bin");
    defer one.deinit();
    var same = try mod.Node.init(allocator, "memory:///a.bin");
    defer same.deinit();
    var other = try mod.Node.init(allocator, "memory:///b.bin");
    defer other.deinit();

    try std.testing.expect(one.eql(&same));
    try std.testing.expect(!one.eql(&other));
    try std.testing.expectEqual(one.hash(), same.hash());
}

test "node owns its url text" {
    const allocator = std.testing.allocator;
    var buffer: [32]u8 = undefined;
    const borrowed = try std.fmt.bufPrint(&buffer, "memory:///{s}", .{"scratch.bin"});

    var node = try mod.Node.init(allocator, borrowed);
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
    var node = try mod.Node.init(allocator, "memory:///with%20space.json");
    defer node.deinit();

    try std.testing.expectEqualStrings("with space.json", node.path());
    try std.testing.expectEqualStrings("memory:///with%20space.json", node.url);
}

test "url characterisation: percent-encoded unicode decodes to utf-8" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, "memory:///caf%C3%A9.json");
    defer node.deinit();

    try std.testing.expectEqualStrings("café.json", node.path());
}

test "url characterisation: a bare percent survives undecoded" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, "memory:///100%.json");
    defer node.deinit();

    // `%.` is not a valid escape, so decoding leaves it alone rather than failing.
    try std.testing.expectEqualStrings("100%.json", node.path());
}

test "url characterisation: a raw space is accepted verbatim" {
    const allocator = std.testing.allocator;
    var node = try mod.Node.init(allocator, "memory:///raw space.json");
    defer node.deinit();

    // `std.Uri` is more permissive than `Foundation.URL`: a raw space survives
    // parsing untouched, so the Swift package's "URL-hostile keys cannot
    // round-trip byte-for-byte" caveat does not carry over.
    try std.testing.expectEqualStrings("raw space.json", node.path());
    try std.testing.expectEqualStrings("memory:///raw space.json", node.url);
}

test "url characterisation: encoded and raw spellings are distinct identities" {
    const allocator = std.testing.allocator;
    var encoded = try mod.Node.init(allocator, "memory:///with%20space.json");
    defer encoded.deinit();
    var raw = try mod.Node.init(allocator, "memory:///with space.json");
    defer raw.deinit();

    // They address the same decoded key but are different URLs, so they are
    // different nodes. Identity is the URL, exactly as in the Swift package,
    // which means a caller that mixes spellings gets two separate assets.
    try std.testing.expectEqualStrings(encoded.path(), raw.path());
    try std.testing.expect(!encoded.eql(&raw));
}
