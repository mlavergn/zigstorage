const std = @import("std");
const log = std.log.scoped(.zigstorage_node_url);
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
    /// One allocation for both the buffer and the text so the slices `NodeUrl`
    /// hands out can never be moved by a later resize.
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
    /// Frees the buffer rather than the text, which is a subslice of it — the
    /// reason both are kept.
    ///
    /// - `allocator`: Allocator the value was taken from.
    fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.buffer);
    }
};

/// An address, canonicalised: the whole of what a `Node` knows about where it
/// points, and nothing about what lives there.
///
/// **Canonicalised at construction, not kept verbatim.** Every percent escape is
/// decoded on the way in and re-encoded on the way out by one rule, so
/// `a b.json` and `a%20b.json` are one address. `text` is the canonical escaped
/// spelling — the one to store, hand to another process, or parse again — and
/// `absolute` is the decoded one, for display.
///
/// Two defaults make an address complete rather than optional: a text naming no
/// routable scheme is a `file://` address, and an empty authority is `localhost`.
/// So `scheme` and `host` are never absent, and construction fails only on a
/// malformed escape.
///
/// Split out of `Node` because it is a subject in its own right — parsing,
/// encoding, and identity have nothing to do with reading or writing bytes, and
/// keeping them together made the one type that carries every verb also carry
/// every URL rule.
pub const NodeUrl = struct {
    const Self = @This();

    /// The scheme a text names when it names none, and the one an unroutable
    /// scheme falls back to.
    pub const default_scheme: mod.Scheme = .file;

    /// The authority an address takes when it carries none.
    pub const default_host: []const u8 = "localhost";

    allocator: std.mem.Allocator,
    /// The scheme that selects a backend, resolved at `init`.
    scheme_value: mod.Scheme,
    /// The canonical spelling: decoded, then re-encoded by one rule. A valid URL
    /// whatever was passed in, and what every backend keys on.
    text: []const u8,
    /// The decoded spelling, for display. **Not round-trippable** — see
    /// `absoluteString`.
    absolute: []const u8,
    /// Percent-decoded host, defaulted when the authority was empty.
    host_component: DecodedComponent,
    /// Percent-decoded path, without its leading slash.
    path_component: DecodedComponent,

    /// Parse and canonicalise `url_text`.
    ///
    /// The single point at which an address becomes canonical, so every backend
    /// keys on one spelling and no two of them can disagree about what an address
    /// means.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `url_text`: The URL to address.
    /// - Returns: The canonical address, owning its own copies.
    pub fn init(allocator: std.mem.Allocator, url_text: []const u8) mod.StorageError!Self {
        // Checked before anything decodes, because decoding passes a bad escape
        // through untouched — it would otherwise survive into the canonical form.
        if (!Self.escapesAreValid(url_text)) {
            log.debug("{s}:{d} :: malformed percent escape [{s}]", .{ @src().file, @src().line, url_text });
            return mod.StorageError.InvalidUrl;
        }

        // A text no parser accepts still addresses something: a local file, which
        // is what the default scheme is for.
        const parsed: ?std.Uri = std.Uri.parse(url_text) catch null;
        const routed: mod.Scheme = if (parsed) |found|
            mod.Scheme.parse(found.scheme) orelse Self.default_scheme
        else
            Self.default_scheme;

        var host_component = try Self.decodeHost(allocator, parsed);
        errdefer host_component.deinit(allocator);

        var path_component = try Self.decodePath(allocator, parsed, url_text);
        errdefer path_component.deinit(allocator);

        const text = Self.canonicalUrl(allocator, routed, host_component.text, path_component.text) catch {
            return mod.StorageError.OutOfMemory;
        };
        errdefer allocator.free(text);

        const absolute = try std.fmt.allocPrint(allocator, "{s}://{s}/{s}", .{
            routed.toString(), host_component.text, path_component.text,
        });

        return .{
            .allocator = allocator,
            .scheme_value = routed,
            .text = text,
            .absolute = absolute,
            .host_component = host_component,
            .path_component = path_component,
        };
    }

    /// Release both spellings and the decoded components.
    ///
    /// An address owns every string it hands out, so nothing it returned outlives
    /// this call.
    pub fn deinit(self: *Self) void {
        self.path_component.deinit(self.allocator);
        self.host_component.deinit(self.allocator);
        self.allocator.free(self.absolute);
        self.allocator.free(self.text);
    }

    /// Which backend this address routes to. Never absent: an address naming no
    /// routable scheme is a `file://` address.
    /// - Returns: The scheme that owns this address.
    pub fn scheme(self: *const Self) mod.Scheme {
        return self.scheme_value;
    }

    /// The container within the scheme — a bucket, or `localhost` for the local
    /// backends. Never absent: an empty authority resolves to `localhost`.
    /// - Returns: The container within the scheme.
    pub fn host(self: *const Self) []const u8 {
        return self.host_component.text;
    }

    /// The key within the container, percent-decoded and without a leading slash.
    ///
    /// The form a backend resolves against: a filesystem path and a map key are
    /// bytes, not a URL.
    /// - Returns: The key within the container.
    pub fn path(self: *const Self) []const u8 {
        return self.path_component.text;
    }

    /// The address with every escape decoded, for display.
    ///
    /// **Not an address to pass back in.** Decoding is lossy for the characters
    /// that delimit a URL: the decoded form of `memory:///a%23b.json` carries a
    /// literal `#`, which re-parses as a different address. `text` is the spelling
    /// to store, hand to another process, or parse again.
    ///
    /// - Returns: The decoded address, borrowed until this value is released.
    pub fn absoluteString(self: *const Self) []const u8 {
        return self.absolute;
    }

    /// Whether this address denotes a directory rather than an asset.
    ///
    /// A trailing slash is the only thing that marks one, since no backend is
    /// consulted — the answer has to come from the address alone.
    /// - Returns: Whether the address denotes a directory.
    pub fn isDirectory(self: *const Self) bool {
        return std.mem.endsWith(u8, self.path(), "/");
    }

    /// Whether two addresses are the same. The decoded spelling is the whole
    /// identity, so two spellings of one address compare equal.
    ///
    /// - `other`: The address to compare against.
    /// - Returns: Whether both name the same asset.
    pub fn eql(self: *const Self, other: *const Self) bool {
        return std.mem.eql(u8, self.absolute, other.absolute);
    }

    /// Hash of the identity, for keying by address. Agrees with `eql`.
    ///
    /// Hashed on the decoded spelling so two spellings of one address land in the
    /// same bucket, which is what makes them one key rather than two.
    /// - Returns: A hash of the decoded address.
    pub fn hash(self: *const Self) u64 {
        return std.hash.Wyhash.hash(0, self.absolute);
    }

    /// Percent-encode `text` into `writer`, leaving only the characters a path may
    /// carry unescaped.
    ///
    /// The one encoding rule, shared with the disk walk so a yielded URL and the
    /// node built from it spell the same. `/` is left alone as a separator, which
    /// is why `%2F` does not survive a round trip — it decodes to a separator and
    /// re-encodes as one.
    ///
    /// - `writer`: Where the encoded text is written.
    /// - `text`: The decoded text to encode.
    pub fn encodePath(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
        try std.Uri.Component.percentEncode(writer, text, Self.isPathSafe);
    }

    /// Whether `char` may appear in a path unescaped.
    ///
    /// The whole encoding rule in one predicate, so the address and the disk walk
    /// cannot drift apart on what needs escaping. `std.Uri` keeps its equivalent
    /// private, which is why this is restated rather than reached for.
    ///
    /// - `char`: The byte to test.
    /// - Returns: Whether the byte is safe unescaped.
    fn isPathSafe(char: u8) bool {
        return switch (char) {
            'A'...'Z', 'a'...'z', '0'...'9' => true,
            '-', '.', '_', '~' => true,
            '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=' => true,
            ':', '@', '/' => true,
            else => false,
        };
    }

    /// Whether every `%` in `text` introduces a two-digit hex escape.
    ///
    /// Exists because decoding passes a malformed escape through untouched: a bad
    /// one would otherwise survive into the canonical form and be stored as if it
    /// were meaningful.
    ///
    /// - `text`: The address text to check.
    /// - Returns: Whether every escape is well formed.
    fn escapesAreValid(text: []const u8) bool {
        var index: usize = 0;
        while (std.mem.indexOfScalarPos(u8, text, index, '%')) |found| {
            if (found + 3 > text.len) return false;
            if (!std.ascii.isHex(text[found + 1]) or !std.ascii.isHex(text[found + 2])) return false;
            index = found + 3;
        }
        return true;
    }

    /// The decoded authority, defaulted when the address carries none.
    ///
    /// Defaulting here rather than at each use is what makes `host` non-optional,
    /// so no caller has to decide what an absent authority means.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `parsed`: The parsed address, or null when the text is not a URL.
    /// - Returns: The decoded host; the caller must deinit it.
    fn decodeHost(allocator: std.mem.Allocator, parsed: ?std.Uri) mod.StorageError!DecodedComponent {
        if (parsed) |found| if (found.host) |raw| {
            var decoded = try DecodedComponent.init(allocator, raw);
            // `scheme:///path` parses to an authority that is present but empty,
            // which names no container and so falls through to the default below,
            // exactly as an absent one does.
            if (decoded.text.len > 0) return decoded;
            decoded.deinit(allocator);
        };
        // The default is a literal, so it is raw: there is nothing to decode.
        return DecodedComponent.init(allocator, .{ .raw = Self.default_host });
    }

    /// The decoded path, without its leading slash.
    ///
    /// Strips the slash once, here, so every backend can join the path onto its
    /// own root without first deciding whether it is rooted.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `parsed`: The parsed address, or null when the text is not a URL.
    /// - `url_text`: The original text, which is the whole path when nothing parsed.
    /// - Returns: The decoded path; the caller must deinit it.
    fn decodePath(allocator: std.mem.Allocator, parsed: ?std.Uri, url_text: []const u8) mod.StorageError!DecodedComponent {
        const component: std.Uri.Component = if (parsed) |found| found.path else .{ .percent_encoded = url_text };
        var decoded = try DecodedComponent.init(allocator, component);
        // The key within the container never carries the leading slash.
        if (std.mem.startsWith(u8, decoded.text, "/")) decoded.text = decoded.text[1..];
        return decoded;
    }

    /// Assemble the canonical address from its decoded parts.
    ///
    /// The writer is backed by `allocator`, so the only way any of this fails is
    /// the allocation — which is why the caller can map the whole run onto one
    /// storage error rather than distinguishing the steps.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `owner`: The scheme the address routes to.
    /// - `host_text`: The decoded authority.
    /// - `path_text`: The decoded path, without its leading slash.
    /// - Returns: The canonical address, owned by the caller.
    fn canonicalUrl(allocator: std.mem.Allocator, owner: mod.Scheme, host_text: []const u8, path_text: []const u8) ![]const u8 {
        var buffer: std.Io.Writer.Allocating = .init(allocator);
        errdefer buffer.deinit();

        const writer = &buffer.writer;
        try writer.writeAll(owner.toString());
        try writer.writeAll("://");
        try Self.encodePath(writer, host_text);
        try writer.writeByte('/');
        try Self.encodePath(writer, path_text);
        return buffer.toOwnedSlice();
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "node url decomposes an empty-authority url" {
    const allocator = std.testing.allocator;
    var node = try mod.NodeUrl.init(allocator, "memory:///a/b.json");
    defer node.deinit();

    try std.testing.expectEqual(mod.Scheme.memory, node.scheme());
    // An empty authority names no container, so it takes the default rather than
    // staying absent.
    try std.testing.expectEqualStrings("localhost", node.host());
    try std.testing.expectEqualStrings("a/b.json", node.path());
    try std.testing.expectEqualStrings("memory://localhost/a/b.json", node.text);
    try std.testing.expect(!node.isDirectory());
}

test "node url exposes a host when the authority is present" {
    const allocator = std.testing.allocator;
    var node = try mod.NodeUrl.init(allocator, "container://localhost/Application%20Support/app.json");
    defer node.deinit();

    try std.testing.expectEqualStrings("localhost", node.host());
    try std.testing.expectEqualStrings("Application Support/app.json", node.path());
}

test "node url recognises a directory by its trailing slash" {
    const allocator = std.testing.allocator;
    var node = try mod.NodeUrl.init(allocator, "memory:///a/b/");
    defer node.deinit();

    try std.testing.expect(node.isDirectory());
    try std.testing.expectEqualStrings("a/b/", node.path());
}

test "node url defaults a url that names no scheme to file" {
    const allocator = std.testing.allocator;

    var bare = try mod.NodeUrl.init(allocator, "/tmp/plain/path");
    defer bare.deinit();
    try std.testing.expectEqual(mod.Scheme.file, bare.scheme());
    try std.testing.expectEqualStrings("tmp/plain/path", bare.path());
    try std.testing.expectEqualStrings("file://localhost/tmp/plain/path", bare.text);

    var empty = try mod.NodeUrl.init(allocator, "");
    defer empty.deinit();
    try std.testing.expectEqual(mod.Scheme.file, empty.scheme());
    try std.testing.expectEqualStrings("", empty.path());
}

test "node url defaults an unroutable scheme to file" {
    const allocator = std.testing.allocator;
    var node = try mod.NodeUrl.init(allocator, "s3://bucket/key");
    defer node.deinit();

    // No scheme is unroutable any more: one no backend owns names a local file,
    // authority and all.
    try std.testing.expectEqual(mod.Scheme.file, node.scheme());
    try std.testing.expectEqualStrings("bucket", node.host());
    try std.testing.expectEqualStrings("key", node.path());
}

test "node url canonicalises both spellings of one address" {
    const allocator = std.testing.allocator;

    var spaced = try mod.NodeUrl.init(allocator, "memory:///a b.json");
    defer spaced.deinit();
    var escaped = try mod.NodeUrl.init(allocator, "memory:///a%20b.json");
    defer escaped.deinit();

    try std.testing.expectEqualStrings("memory://localhost/a%20b.json", spaced.text);
    try std.testing.expectEqualStrings(spaced.text, escaped.text);
    try std.testing.expectEqualStrings("memory://localhost/a b.json", spaced.absoluteString());
    try std.testing.expect(spaced.eql(&escaped));
    try std.testing.expectEqual(spaced.hash(), escaped.hash());
}

test "node url escapes the delimiters that would truncate an address" {
    const allocator = std.testing.allocator;

    // Unescaped, `#` and `?` start a fragment and a query, so the address would
    // name a different asset than the caller wrote.
    var node = try mod.NodeUrl.init(allocator, "memory:///a%23b%3Fc.json");
    defer node.deinit();
    try std.testing.expectEqualStrings("memory://localhost/a%23b%3Fc.json", node.text);
    try std.testing.expectEqualStrings("a#b?c.json", node.path());
}

test "node url folds an escaped separator into a real one" {
    const allocator = std.testing.allocator;

    // Everything decodes, with no exception for `%2F`: it becomes a separator and
    // re-encodes as one, so the two spell the same address.
    var escaped = try mod.NodeUrl.init(allocator, "memory:///a%2Fb.json");
    defer escaped.deinit();
    var plain = try mod.NodeUrl.init(allocator, "memory:///a/b.json");
    defer plain.deinit();

    try std.testing.expectEqualStrings(plain.text, escaped.text);
    try std.testing.expect(plain.eql(&escaped));
}

test "node url rejects a malformed percent escape" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "memory:///a%ZZ.json", "memory:///a%2.json", "memory:///trailing%" }) |text| {
        try std.testing.expectError(
            mod.StorageError.InvalidUrl,
            mod.NodeUrl.init(allocator, text),
        );
    }
}

test "node url characterisation: percent-encoded space decodes" {
    const allocator = std.testing.allocator;
    var node = try mod.NodeUrl.init(allocator, "memory:///with%20space.json");
    defer node.deinit();

    try std.testing.expectEqualStrings("with space.json", node.path());
    try std.testing.expectEqualStrings("memory://localhost/with%20space.json", node.text);
}

test "node url characterisation: percent-encoded unicode decodes to utf-8" {
    const allocator = std.testing.allocator;
    var node = try mod.NodeUrl.init(allocator, "memory:///caf%C3%A9.json");
    defer node.deinit();

    try std.testing.expectEqualStrings("café.json", node.path());
}

test "node url characterisation: a bare percent is rejected" {
    const allocator = std.testing.allocator;

    // `%.j` is not a valid escape. Nothing decoded the address as a whole before,
    // so it survived untouched; canonicalising means it is caught at construction
    // instead of silently becoming part of a key.
    try std.testing.expectError(
        mod.StorageError.InvalidUrl,
        mod.NodeUrl.init(allocator, "memory:///100%.json"),
    );
}

test "node url characterisation: a raw space is accepted and escaped" {
    const allocator = std.testing.allocator;
    var node = try mod.NodeUrl.init(allocator, "memory:///raw space.json");
    defer node.deinit();

    // `std.Uri` accepts a raw space where `Foundation.URL` would not, so the
    // address parses; canonicalising is what makes it a legal URL on the way out.
    try std.testing.expectEqualStrings("raw space.json", node.path());
    try std.testing.expectEqualStrings("memory://localhost/raw%20space.json", node.text);
}

test "node url characterisation: encoded and raw spellings are one identity" {
    const allocator = std.testing.allocator;
    var encoded = try mod.NodeUrl.init(allocator, "memory:///with%20space.json");
    defer encoded.deinit();
    var raw = try mod.NodeUrl.init(allocator, "memory:///with space.json");
    defer raw.deinit();

    // Both decode to one key and canonicalise to one address, so they are one
    // node. Mixing spellings can no longer produce two separate assets.
    try std.testing.expectEqualStrings(encoded.path(), raw.path());
    try std.testing.expectEqualStrings(encoded.text, raw.text);
    try std.testing.expect(encoded.eql(&raw));
}
