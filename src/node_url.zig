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

    /// Decodes `component`, allocating exactly once.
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
        return Self{ .buffer = buffer, .text = text };
    }

    /// Releases the decoded component.
    ///
    /// Frees the buffer rather than the text, which is a subslice of it — the
    /// reason both are kept.
    ///
    /// - `allocator`: Allocator the value was taken from.
    fn deinit(self: *Self, allocator: std.mem.Allocator) void {
        allocator.free(self.buffer);
    }
};

/// The parts every spelling of an address is assembled from.
///
/// Bundled because the two assemblers take the same five values and differ only
/// in how they write them, so passing them separately would be two
/// five-parameter signatures that have to be kept in step by hand.
const AddressParts = struct {
    const Self = @This();

    /// The scheme the address routes to.
    owner: mod.Scheme,
    /// The decoded authority.
    host_text: []const u8,
    /// The decoded path, without its leading slash.
    path_text: []const u8,
    /// The port from the authority, or null when the address named none.
    port_value: ?u16,
    /// The verbatim query, or null when the address carried none.
    query_text: ?[]const u8,
};

/// A Windows UNC path split into the server that names it and the rest.
const UncPath = struct {
    const Self = @This();

    /// The server, which becomes the address's authority.
    server: []const u8,
    /// The share and everything beneath it, without the server.
    rest: []const u8,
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
/// routable scheme is a `file://` address, and an empty authority is `localhost`,
/// so `scheme` and `host` are never absent.
///
/// What an address may carry is narrower than what a URL may spell. Construction
/// fails on a malformed escape, on userinfo or a fragment, and on a port or query
/// given to a scheme that resolves through the path and so cannot see one.
///
/// **One rule here looks like it belongs to a backend, and does not: a schemeless
/// text beginning `~` puts the tilde in the *authority* rather than the path.**
/// Only `file://` gives a tilde any meaning, so the natural place for it would be
/// that backend — but by then it is unrecoverable. This type strips the leading
/// separator from a path, so `~/x` and `file:///~/x` canonicalise to one address:
/// the same URL text, the same path, the same hash. A backend receiving either has
/// nothing left to tell them apart with, and a home directory and a directory
/// literally named `~` would have to be the same thing.
///
/// Putting the marker in the authority keeps them separate — `file://~/x` is a
/// home, `file:///~/x` is the absolute path `/~/x` — and it is *spelling* rather
/// than resolution: nothing here knows what a tilde expands to, or that a home
/// directory exists. `FileBackend` owns all of that. This is the same kind of rule
/// as `default_scheme` below, which is already `.file` for the same reason: how a
/// text becomes an address is this type's job, whichever backend the address ends
/// up routing to.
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
    /// The port from the authority, or null when the address named none.
    ///
    /// Never defaulted, unlike the scheme and the host: synthesising `:443` for
    /// an `https://` address would need a scheme-to-default-port table, which is
    /// per-scheme URL knowledge this type exists to avoid. The consequence is
    /// that an explicit `:443` and an absent port are distinct addresses.
    port_value: ?u16,
    /// The query, **carried verbatim** rather than decoded, or null when the
    /// address carried none. See `query` for why it is the one component that
    /// does not decode.
    query_text: ?[]const u8,

    /// Parses and canonicalises `url_text`.
    ///
    /// The single point at which an address becomes canonical, so every backend
    /// keys on one spelling and no two of them can disagree about what an address
    /// means.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `url_text`: The URL to address.
    /// - Returns: The canonical address, owning its own copies.
    pub fn init(allocator: std.mem.Allocator, url_text: []const u8) mod.StorageError!Self {
        return Self.initOn(allocator, url_text, mod.Platform.is_windows);
    }

    /// `init` for a chosen platform, so the Windows rules are testable on any.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `url_text`: The URL to address.
    /// - `windows`: Whether a drive-letter path is read as a path.
    /// - Returns: The canonical address, owning its own copies.
    fn initOn(allocator: std.mem.Allocator, url_text: []const u8, windows: bool) mod.StorageError!Self {
        // A Windows drive path parses as a URL whose scheme is the drive letter —
        // `C:/Users/me` as scheme `C` and path `/Users/me` — and so lost its drive and
        // resolved against the working directory's. It is a path, so it is spelled
        // as `initPath` spells one: both separators split it, and a `%` in a name is
        // a character rather than an escape.
        if (windows and Self.isDrivePath(url_text)) {
            var spelled: std.Io.Writer.Allocating = .init(allocator);
            defer spelled.deinit();
            const is_directory = Self.isSeparator(url_text[url_text.len - 1], true);
            Self.writePathUrlOn(&spelled.writer, "file", url_text, is_directory, true) catch return mod.StorageError.OutOfMemory;
            return Self.initOn(allocator, spelled.written(), windows);
        }

        // Checked before anything decodes, because decoding passes a bad escape
        // through untouched — it would otherwise survive into the canonical form.
        if (!Self.escapesAreValid(url_text)) {
            log.debug("{s}:{d} :: malformed percent escape [{s}]", .{ @src().file, @src().line, url_text });
            return mod.StorageError.InvalidUrl;
        }

        // A text no parser accepts still addresses something: a local file, which
        // is what the default scheme is for — but only a text that never claimed to
        // be a URL. `https://host:99999/upload` failing on its port is a mistake, and
        // reading it as a path wrote the upload to disk.
        const parsed: ?std.Uri = std.Uri.parse(url_text) catch |err| blk: {
            if (Self.claimsScheme(url_text)) {
                log.debug("{s}:{d} :: malformed address [{s}] [{t}]", .{ @src().file, @src().line, url_text, err });
                return mod.StorageError.InvalidUrl;
            }
            break :blk null;
        };
        const routed: mod.Scheme = if (parsed) |found|
            mod.Scheme.parse(found.scheme) orelse Self.default_scheme
        else
            Self.default_scheme;

        // Before anything is allocated, so a refused address costs nothing.
        try Self.rejectUnrepresentable(parsed, routed, url_text);

        // A schemeless text beginning `~` names a home directory, and the tilde
        // belongs in the *authority* rather than the path. `file:///~/notes.txt` is
        // the absolute path `/~/notes.txt` — a directory that happens to be called
        // `~` — so leaving the marker in the path would make the two spellings one
        // address and the literal one unreachable. Nothing here knows what a tilde
        // resolves to; that is `FileBackend`'s, which reads the authority.
        const marked = parsed == null and Self.namesHome(url_text);

        var host_component = if (marked)
            try DecodedComponent.init(allocator, .{ .raw = "~" })
        else
            try Self.decodeHost(allocator, parsed);
        errdefer host_component.deinit(allocator);
        try Self.requireRepresentableHost(host_component.text, url_text);

        var path_component = if (marked)
            try DecodedComponent.init(allocator, .{ .percent_encoded = Self.beneathHome(url_text) })
        else
            try Self.decodePath(allocator, parsed, url_text);
        errdefer path_component.deinit(allocator);

        const port_value: ?u16 = if (parsed) |found| found.port else null;

        const query_text: ?[]const u8 = if (Self.queryOf(parsed)) |raw|
            try allocator.dupe(u8, raw)
        else
            null;
        errdefer if (query_text) |value| {
            allocator.free(value);
        };

        const text = Self.canonicalUrl(allocator, .{
            .owner = routed,
            .host_text = host_component.text,
            .path_text = path_component.text,
            .port_value = port_value,
            .query_text = query_text,
        }) catch {
            return mod.StorageError.OutOfMemory;
        };
        errdefer allocator.free(text);

        const absolute = try Self.decodedUrl(allocator, .{
            .owner = routed,
            .host_text = host_component.text,
            .path_text = path_component.text,
            .port_value = port_value,
            .query_text = query_text,
        });

        return Self{
            .allocator = allocator,
            .scheme_value = routed,
            .text = text,
            .absolute = absolute,
            .host_component = host_component,
            .path_component = path_component,
            .port_value = port_value,
            .query_text = query_text,
        };
    }

    /// Releases both spellings and the decoded components.
    ///
    /// An address owns every string it hands out, so nothing it returned outlives
    /// this call.
    pub fn deinit(self: *Self) void {
        if (self.query_text) |value| {
            self.allocator.free(value);
        }
        self.path_component.deinit(self.allocator);
        self.host_component.deinit(self.allocator);
        self.allocator.free(self.absolute);
        self.allocator.free(self.text);
    }

    /// Reports which backend this address routes to.
    ///
    /// Never absent: text naming no routable scheme is read as a `file://` address,
    /// so every address routes somewhere. The cost is that an unroutable scheme is
    /// not rejected — `s3://bucket/key` resolves against the filesystem — which is
    /// the price of the scheme never being optional.
    ///
    /// - Returns: The scheme that owns this address.
    pub fn scheme(self: *const Self) mod.Scheme {
        return self.scheme_value;
    }

    /// Reports the container within the scheme.
    ///
    /// A remote authority for the network schemes, and `localhost` for the local
    /// ones. Never absent and never empty: an address whose authority is missing or
    /// empty resolves to `localhost`, so no caller has to decide what an absent one
    /// meant.
    ///
    /// - Returns: The container within the scheme, borrowed until this value is released.
    pub fn host(self: *const Self) []const u8 {
        return self.host_component.text;
    }

    /// Reports the key within the container, decoded and without a leading slash.
    ///
    /// The form a backend resolves against, since a filesystem path and a map key are
    /// bytes rather than a URL. The leading slash is stripped once here, so a backend
    /// can join the key onto its own root without deciding whether it is rooted.
    /// Because `%2F` decodes to a separator, it does not survive a round trip back
    /// into the canonical spelling.
    ///
    /// - Returns: The key within the container, borrowed until this value is released.
    pub fn path(self: *const Self) []const u8 {
        return self.path_component.text;
    }

    /// Reports the port the address named.
    ///
    /// Answers "which port did the caller ask for", never "which port will be used":
    /// a scheme's default is not synthesised, so a backend that needs one supplies
    /// its own, and `https://h/a` and `https://h:443/a` are two addresses over one
    /// resource. Only the network schemes can carry a port at all — a local address
    /// naming one is refused at `init`.
    ///
    /// - Returns: The port from the authority, or null when the address named none.
    pub fn port(self: *const Self) ?u16 {
        return self.port_value;
    }

    /// Reports the query, without its leading `?`.
    ///
    /// **The one component that is never decoded**, and deliberately. Decoding
    /// and re-encoding a query changes what it means: `?a=x%26y` is one parameter
    /// whose value contains an ampersand, and folding that escape the way the path
    /// folds `%2F` would re-spell it as two parameters. The library never reads a
    /// query — it routes on the path — so the only correct thing to do with one is
    /// transmit exactly what the caller wrote. The cost is that two spellings of
    /// one query are two identities, which is right for a component only the
    /// server can interpret.
    ///
    /// - Returns: The verbatim query, borrowed until this value is released.
    pub fn query(self: *const Self) ?[]const u8 {
        return self.query_text;
    }

    /// Reports the address with every escape decoded, for display.
    ///
    /// **Not an address to pass back in.** Decoding is lossy for the characters
    /// that delimit a URL: the decoded form of `memory:///a%23b.json` carries a
    /// literal `#`, which no longer re-parses as a different address — it is now
    /// refused outright — but is still not the address that was passed in. `text`
    /// is the spelling to store, hand to another process, or parse again.
    ///
    /// The query is the exception in the other direction: it appears here exactly
    /// as it appears in `text`, because it is never decoded. See `query`.
    ///
    /// - Returns: The decoded address, borrowed until this value is released.
    pub fn absoluteString(self: *const Self) []const u8 {
        return self.absolute;
    }

    /// Reports whether this address denotes a directory rather than an asset.
    ///
    /// A trailing slash is the only thing that marks one, since no backend is
    /// consulted — the answer has to come from the address alone.
    /// - Returns: Whether the address denotes a directory.
    pub fn isDirectory(self: *const Self) bool {
        return std.mem.endsWith(u8, self.path(), "/");
    }

    /// Reports whether two addresses name the same asset.
    ///
    /// The canonical spelling is the whole identity, so two spellings of one address
    /// — `a b.json` and `a%20b.json` — compare equal, and nothing else about the value
    /// is consulted. Canonical rather than decoded: decoding is lossy for the
    /// delimiters, so `a%3Fb` (a path containing `?`) and `a?b` (a path and a query)
    /// decoded alike, and a move between them did nothing and reported success. The
    /// canonical text is what every backend keys on. Agrees with `hash` by
    /// construction, since both read the same field.
    ///
    /// - `other`: The address to compare against.
    /// - Returns: Whether both name the same asset.
    pub fn eql(self: *const Self, other: *const Self) bool {
        return std.mem.eql(u8, self.text, other.text);
    }

    /// Hashes the identity, for keying by address.
    ///
    /// Hashed on the canonical spelling so two spellings of one address land in the
    /// same bucket, which is what makes them one key rather than two. Agrees with
    /// `eql`, so a map keyed on this never sees one asset as two entries.
    ///
    /// - Returns: A hash of the canonical address.
    pub fn hash(self: *const Self) u64 {
        return std.hash.Wyhash.hash(0, self.text);
    }

    /// Spells an absolute filesystem path as a `file://` URL.
    ///
    /// Each segment is encoded by `encodePath`, the rule every other address is
    /// spelled by, so `Node.initPath`'s node and one yielded by a walk agree. Every
    /// segment is preceded by `/`, which also gives a Windows drive path
    /// (`C:\a` → `file:///C:/a`) the root slash a URL needs.
    ///
    /// - `writer`: Where the URL is written.
    /// - `absolute`: A resolved, absolute filesystem path.
    /// - `is_directory`: Whether to end with the slash that marks a directory.
    pub fn writeFileUrl(writer: *std.Io.Writer, absolute: []const u8, is_directory: bool) std.Io.Writer.Error!void {
        return Self.writePathUrl(writer, "file", absolute, is_directory);
    }

    /// Spells a filesystem path as a URL in `scheme`, each segment escaped.
    ///
    /// The general form of `writeFileUrl`, for a rooted scheme whose path is
    /// relative to its root (`container:///a%20b/c`).
    ///
    /// - `writer`: Where the URL is written.
    /// - `scheme_name`: The scheme's name, without `://`.
    /// - `fs_path`: The path, absolute or relative to the scheme's root.
    /// - `is_directory`: Whether to end with the slash that marks a directory.
    pub fn writePathUrl(writer: *std.Io.Writer, scheme_name: []const u8, fs_path: []const u8, is_directory: bool) std.Io.Writer.Error!void {
        return Self.writePathUrlOn(writer, scheme_name, fs_path, is_directory, mod.Platform.is_windows);
    }

    /// `writePathUrl` for a chosen platform, so the Windows rules are testable on any.
    ///
    /// On Windows a UNC path (`\\server\share\f`) names its server in the
    /// authority — `file://server/share/f` — rather than as a first segment, which
    /// read back as a path on the current drive.
    ///
    /// - `writer`: Where the URL is written.
    /// - `scheme_name`: The scheme's name, without `://`.
    /// - `fs_path`: The path, absolute or relative to the scheme's root.
    /// - `is_directory`: Whether to end with the slash that marks a directory.
    /// - `windows`: Whether `\\` separates and a UNC prefix names a server.
    pub fn writePathUrlOn(writer: *std.Io.Writer, scheme_name: []const u8, fs_path: []const u8, is_directory: bool, windows: bool) std.Io.Writer.Error!void {
        try writer.print("{s}://", .{scheme_name});
        var rest = fs_path;
        if (windows) {
            if (Self.uncPath(fs_path)) |unc| {
                try Self.encodePath(writer, unc.server);
                rest = unc.rest;
            }
        }
        const wrote = try Self.writeSegments(writer, rest, windows);
        // A path with no segments is the root itself, which is a directory.
        if (is_directory or !wrote) {
            try writer.writeByte('/');
        }
    }

    /// Writes each segment of a filesystem path as `/segment`, escaped.
    ///
    /// The one place a path's separators become a URL's, so `initPath`, a resolved
    /// link and a disk walk cannot disagree about where a segment ends.
    ///
    /// - `writer`: Where the segments are written.
    /// - `fs_path`: The path to split.
    /// - `windows`: Whether `\\` separates as well as `/`.
    /// - Returns: Whether any segment was written.
    pub fn writeSegments(writer: *std.Io.Writer, fs_path: []const u8, windows: bool) std.Io.Writer.Error!bool {
        const separators = if (windows) "/\\" else "/";
        var segments = std.mem.tokenizeAny(u8, fs_path, separators);
        var wrote = false;
        while (segments.next()) |segment| {
            try writer.writeByte('/');
            try Self.encodePath(writer, segment);
            wrote = true;
        }
        return wrote;
    }

    /// Splits a Windows UNC path into its server and the rest, or reports it is not one.
    ///
    /// Two leading separators and a server name. The `\\?\` and `\\.\` device
    /// prefixes are not servers, and are left to read as ordinary paths.
    ///
    /// - `fs_path`: The path to inspect.
    /// - Returns: The server and the rest, or null when the path is not UNC.
    pub fn uncPath(fs_path: []const u8) ?UncPath {
        if (fs_path.len < 3 or !Self.isSeparator(fs_path[0], true) or !Self.isSeparator(fs_path[1], true)) {
            return null;
        }
        const tail = fs_path[2..];
        const cut = std.mem.findAny(u8, tail, "/\\") orelse tail.len;
        const server = tail[0..cut];
        if (server.len == 0 or std.mem.eql(u8, server, "?") or std.mem.eql(u8, server, ".")) {
            return null;
        }
        return UncPath{ .server = server, .rest = tail[cut..] };
    }

    /// Reports whether a text is a Windows drive path: a letter, a colon, a separator.
    ///
    /// - `text`: The text to inspect.
    /// - Returns: Whether it begins with a drive.
    fn isDrivePath(text: []const u8) bool {
        return text.len >= 3 and std.ascii.isAlphabetic(text[0]) and text[1] == ':' and Self.isSeparator(text[2], true);
    }

    /// Reports whether a byte separates path segments.
    ///
    /// - `byte`: The byte to test.
    /// - `windows`: Whether `\\` separates as well as `/`.
    /// - Returns: Whether it is a separator.
    fn isSeparator(byte: u8, windows: bool) bool {
        return byte == '/' or (windows and byte == '\\');
    }

    /// Percent-encodes `text` into `writer`, leaving only the characters a path may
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

    /// Builds the address of `child_name` inside the directory address `directory`.
    ///
    /// What `move` needs when a destination turns out to be a directory and the
    /// asset lands *inside* it: the resulting address is one neither the source nor
    /// the destination names, so it has to be spelled from the two of them.
    ///
    /// `child_name` is decoded text — a filesystem name or a map key segment — and
    /// is encoded here by the same rule as every other path, so the address this
    /// returns and a node built from it spell the same thing.
    ///
    /// Takes an allocator rather than reaching for a node's, which is the exception
    /// ZIGSTYLE allows for a static with no instance to hang on: there is no `NodeUrl`
    /// here to own the result, and the callers deliberately supply different ones —
    /// a node's allocator for a result the caller frees, and `memory://`'s store
    /// allocator for a key the map keeps.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `directory`: Canonical address of the directory, with or without its
    ///   trailing slash.
    /// - `child_name`: Decoded name of the child within it. An empty name is
    ///   `InvalidUrl`: an address that names nothing has no name to nest under, and
    ///   the guard lives here rather than at each caller because it is this
    ///   function's own invariant.
    /// - `is_directory`: Whether the child is itself a directory, which decides the
    ///   trailing slash that marks one.
    /// - Returns: The canonical address of the child, owned by the caller.
    pub fn childUrl(allocator: std.mem.Allocator, directory: []const u8, child_name: []const u8, is_directory: bool) mod.StorageError![]u8 {
        if (child_name.len == 0) {
            return mod.StorageError.InvalidUrl;
        }

        var buffer: std.Io.Writer.Allocating = .init(allocator);
        errdefer buffer.deinit();

        const writer = &buffer.writer;
        // Every failure below is the allocation behind the writer, so the whole run
        // maps onto one error rather than distinguishing steps that cannot differ.
        writer.writeAll(std.mem.trimEnd(u8, directory, "/")) catch return mod.StorageError.OutOfMemory;
        writer.writeByte('/') catch return mod.StorageError.OutOfMemory;
        Self.encodePath(writer, child_name) catch return mod.StorageError.OutOfMemory;
        if (is_directory) {
            writer.writeByte('/') catch return mod.StorageError.OutOfMemory;
        }
        return buffer.toOwnedSlice() catch mod.StorageError.OutOfMemory;
    }

    /// Reports whether a text presents itself as a URL rather than a path.
    ///
    /// An authority marker anywhere, or a leading name this library routes followed
    /// by a colon. A Windows drive path (`C:\x`) is neither, since no scheme is
    /// called `C`.
    ///
    /// - `text`: The address as the caller wrote it.
    /// - Returns: Whether a parse failure is a malformed URL rather than a path.
    fn claimsScheme(text: []const u8) bool {
        if (std.mem.find(u8, text, "://") != null) {
            return true;
        }
        const colon = std.mem.findScalar(u8, text, ':') orelse return false;
        return mod.Scheme.parse(text[0..colon]) != null;
    }

    /// Reports whether a schemeless text names the home directory.
    ///
    /// A leading `~`, alone or before a separator — the rule a shell applies to a
    /// word. `~bob/notes.txt` is not one, because naming another user's home needs a
    /// password-database lookup nothing here exposes, and `docs/~/notes.txt` is a
    /// directory that happens to be called `~`.
    ///
    /// - `text`: The address as the caller wrote it.
    /// - Returns: Whether it begins at a home directory.
    fn namesHome(text: []const u8) bool {
        if (text.len == 0 or text[0] != '~') {
            return false;
        }
        return text.len == 1 or text[1] == '/';
    }

    /// Reports what a schemeless home address names beneath the home directory.
    ///
    /// - `text`: The address as the caller wrote it, beginning with a home marker.
    /// - Returns: The path beneath the home, borrowed from `text`; empty for the
    ///   home itself.
    fn beneathHome(text: []const u8) []const u8 {
        return if (text.len <= 2) "" else text[2..];
    }

    /// Reports whether `char` may appear in a path unescaped.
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

    /// Refuses a decoded host that would re-encode as different syntax.
    ///
    /// The canonical spelling writes the host back with the path's escaping, which
    /// leaves `@`, `:` and `/` bare — so a host escaping one of them came back as
    /// live syntax: `tok%3Asecret%40api.example.com` as a credential the userinfo
    /// rule exists to refuse, and `evil.com%2F.good.com` as a host reporting a
    /// suffix it would never be sent to. Only a bracketed IPv6 literal may hold a
    /// `:`, and it must hold nothing but an address.
    ///
    /// - `authority`: The decoded host.
    /// - `url_text`: The original text, for the diagnostic.
    fn requireRepresentableHost(authority: []const u8, url_text: []const u8) mod.StorageError!void {
        if (Self.isAddressLiteral(authority)) {
            return;
        }
        for (authority) |byte| {
            const delimits = switch (byte) {
                '/', '?', '#', '@', ':', '[', ']', '\\', '%' => true,
                else => byte <= ' ' or byte == 0x7f,
            };
            if (delimits) {
                log.debug("{s}:{d} :: host decodes to url syntax [{s}]", .{ @src().file, @src().line, url_text });
                return mod.StorageError.InvalidUrl;
            }
        }
    }

    /// Reports whether a host is a bracketed IPv6 literal, such as `[::1]`.
    ///
    /// Hex digits, colons and the dots of an embedded IPv4 tail, and nothing else;
    /// a zone identifier is not accepted.
    ///
    /// - `authority`: The decoded host.
    /// - Returns: Whether it is a literal, to be written back verbatim.
    fn isAddressLiteral(authority: []const u8) bool {
        if (authority.len < 3 or authority[0] != '[' or authority[authority.len - 1] != ']') {
            return false;
        }
        for (authority[1 .. authority.len - 1]) |byte| {
            if (!std.ascii.isHex(byte) and byte != ':' and byte != '.') {
                return false;
            }
        }
        return true;
    }

    /// Writes a host into a canonical address.
    ///
    /// The path's escaping, except for a bracketed IPv6 literal, whose brackets and
    /// colons are the syntax that makes it one and so are written as they stand.
    /// `requireRepresentableHost` has already refused everything else that could
    /// read back as a delimiter.
    ///
    /// - `writer`: Where the host is written.
    /// - `authority`: The decoded host.
    fn encodeHost(writer: *std.Io.Writer, authority: []const u8) std.Io.Writer.Error!void {
        if (Self.isAddressLiteral(authority)) {
            return writer.writeAll(authority);
        }
        return Self.encodePath(writer, authority);
    }

    /// Reports whether every `%` in `text` introduces a two-digit hex escape.
    ///
    /// Exists because decoding passes a malformed escape through untouched: a bad
    /// one would otherwise survive into the canonical form and be stored as if it
    /// were meaningful.
    ///
    /// - `text`: The address text to check.
    /// - Returns: Whether every escape is well formed.
    fn escapesAreValid(text: []const u8) bool {
        var index: usize = 0;
        while (std.mem.findScalarPos(u8, text, index, '%')) |found| {
            if (found + 3 > text.len) {
                return false;
            }
            if (!std.ascii.isHex(text[found + 1]) or !std.ascii.isHex(text[found + 2])) {
                return false;
            }
            index = found + 3;
        }
        return true;
    }

    /// Decodes the authority, defaulting it when the address carries none.
    ///
    /// Defaulting here rather than at each use is what makes `host` non-optional,
    /// so no caller has to decide what an absent authority means.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `parsed`: The parsed address, or null when the text is not a URL.
    /// - Returns: The decoded host; the caller must deinit it.
    fn decodeHost(allocator: std.mem.Allocator, parsed: ?std.Uri) mod.StorageError!DecodedComponent {
        if (parsed) |found| {
            if (found.host) |raw| {
                var decoded = try DecodedComponent.init(allocator, raw);
                // `scheme:///path` parses to an authority that is present but empty,
                // which names no container and so falls through to the default below,
                // exactly as an absent one does.
                if (decoded.text.len > 0) {
                    return decoded;
                }
                decoded.deinit(allocator);
            }
        }
        // The default is a literal, so it is raw: there is nothing to decode.
        return DecodedComponent.init(allocator, .{ .raw = Self.default_host });
    }

    /// Decodes the path and strips its leading slash.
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
        if (std.mem.startsWith(u8, decoded.text, "/")) {
            decoded.text = decoded.text[1..];
        }
        return decoded;
    }

    /// Reports whether `owner` addresses a remote authority.
    ///
    /// A remote scheme can carry a port and a query; a local one resolves through the
    /// path and can carry neither. This is the one place the URL rules consult the
    /// scheme at all.
    ///
    /// The one place the URL rules consult the scheme. Exhaustive rather than an
    /// `else`, so a scheme added later cannot compile until someone decides which
    /// side of this line it falls on.
    ///
    /// - `owner`: The scheme the address routes to.
    /// - Returns: Whether the scheme addresses a remote authority.
    fn isRemote(owner: mod.Scheme) bool {
        return switch (owner) {
            .http, .https => true,
            .file, .memory, .container, .bundle => false,
        };
    }

    /// Refuses the components this library cannot represent.
    ///
    /// Exists because silently dropping one makes two addresses name a single
    /// asset while reading as different nodes — `memory:///a#b.json` resolved to
    /// `a`, exactly as `memory:///a` did. Userinfo and a fragment are refused for
    /// every scheme: neither is ever transmitted, so carrying one would buy a
    /// distinction no request can express, and quietly stripping a credential
    /// surfaces later as an unexplainable rejection by the server. A port and a
    /// query are refused for the local schemes only, which resolve through the
    /// path and so can see neither.
    ///
    /// - `parsed`: The parsed address, or null when the text is not a URL.
    /// - `owner`: The scheme the address routes to.
    /// - `url_text`: The original text, for the diagnostic.
    fn rejectUnrepresentable(parsed: ?std.Uri, owner: mod.Scheme, url_text: []const u8) mod.StorageError!void {
        // Nothing parsed means the text is a bare path, which has no components
        // to refuse — a `?` in it is a character in a filename, not a delimiter.
        const found = parsed orelse return;

        if (found.user != null or found.password != null) {
            log.debug("{s}:{d} :: address carries userinfo [{s}]", .{ @src().file, @src().line, url_text });
            return mod.StorageError.InvalidUrl;
        }
        if (found.fragment != null) {
            log.debug("{s}:{d} :: address carries a fragment [{s}]", .{ @src().file, @src().line, url_text });
            return mod.StorageError.InvalidUrl;
        }
        // The query is carried verbatim, so it reaches the request line exactly as
        // written: a space would end the target there, and a CR or LF would end the
        // line and begin a header — or a second request — of the caller's choosing.
        if (Self.queryOf(parsed)) |verbatim| {
            for (verbatim) |byte| {
                if (byte <= ' ' or byte == 0x7f) {
                    log.debug("{s}:{d} :: query carries a space or control byte", .{ @src().file, @src().line });
                    return mod.StorageError.InvalidUrl;
                }
            }
        }
        if (Self.isRemote(owner)) {
            return;
        }

        if (found.port != null) {
            log.debug("{s}:{d} :: local scheme cannot carry a port [{s}]", .{ @src().file, @src().line, url_text });
            return mod.StorageError.InvalidUrl;
        }
        if (found.query != null) {
            log.debug("{s}:{d} :: local scheme cannot carry a query [{s}]", .{ @src().file, @src().line, url_text });
            return mod.StorageError.InvalidUrl;
        }
    }

    /// Reports the query exactly as the caller spelled it.
    ///
    /// Reaches past `std.Uri.Component` to the raw text rather than decoding,
    /// which is the whole point — see `query`.
    ///
    /// - `parsed`: The parsed address, or null when the text is not a URL.
    /// - Returns: The verbatim query, borrowed from the caller's text.
    fn queryOf(parsed: ?std.Uri) ?[]const u8 {
        const found = parsed orelse return null;
        const component = found.query orelse return null;
        return switch (component) {
            .raw, .percent_encoded => |string| string,
        };
    }

    /// Assembles the canonical address from its parts.
    ///
    /// The writer is backed by `allocator`, so the only way any of this fails is
    /// the allocation — which is why the caller can map the whole run onto one
    /// storage error rather than distinguishing the steps.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `parts`: The components to assemble.
    /// - Returns: The canonical address, owned by the caller.
    fn canonicalUrl(allocator: std.mem.Allocator, parts: AddressParts) ![]const u8 {
        var buffer: std.Io.Writer.Allocating = .init(allocator);
        errdefer buffer.deinit();

        const writer = &buffer.writer;
        try writer.writeAll(parts.owner.toString());
        try writer.writeAll("://");
        try Self.encodeHost(writer, parts.host_text);
        if (parts.port_value) |value| {
            try writer.print(":{d}", .{value});
        }
        try writer.writeByte('/');
        try Self.encodePath(writer, parts.path_text);
        // Verbatim, and so the one part of the address that is byte-identical in
        // both spellings.
        if (parts.query_text) |value| {
            try writer.print("?{s}", .{value});
        }
        return buffer.toOwnedSlice();
    }

    /// Assembles the decoded address from its parts.
    ///
    /// The display spelling: the same components as `canonicalUrl` with nothing
    /// re-escaped on the way out.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `parts`: The components to assemble.
    /// - Returns: The decoded address, owned by the caller.
    fn decodedUrl(allocator: std.mem.Allocator, parts: AddressParts) mod.StorageError![]const u8 {
        var buffer: std.Io.Writer.Allocating = .init(allocator);
        errdefer buffer.deinit();

        const writer = &buffer.writer;
        writer.print("{s}://{s}", .{ parts.owner.toString(), parts.host_text }) catch return mod.StorageError.OutOfMemory;
        if (parts.port_value) |value| {
            writer.print(":{d}", .{value}) catch return mod.StorageError.OutOfMemory;
        }
        writer.print("/{s}", .{parts.path_text}) catch return mod.StorageError.OutOfMemory;
        if (parts.query_text) |value| {
            writer.print("?{s}", .{value}) catch return mod.StorageError.OutOfMemory;
        }
        return buffer.toOwnedSlice() catch mod.StorageError.OutOfMemory;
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

test "node url carries a port and a query for a network scheme" {
    const allocator = std.testing.allocator;
    var node = try mod.NodeUrl.init(allocator, "https://example.com:8443/files/report.bin?v=2");
    defer node.deinit();

    try std.testing.expectEqual(mod.Scheme.https, node.scheme());
    try std.testing.expectEqualStrings("example.com", node.host());
    try std.testing.expectEqual(@as(?u16, 8443), node.port().?);
    try std.testing.expectEqualStrings("files/report.bin", node.path());
    try std.testing.expectEqualStrings("v=2", node.query().?);
    try std.testing.expectEqualStrings("https://example.com:8443/files/report.bin?v=2", node.text);
    try std.testing.expectEqualStrings("https://example.com:8443/files/report.bin?v=2", node.absoluteString());
}

test "node url leaves a default port unsynthesised" {
    const allocator = std.testing.allocator;

    var implicit = try mod.NodeUrl.init(allocator, "https://example.com/a");
    defer implicit.deinit();
    var explicit = try mod.NodeUrl.init(allocator, "https://example.com:443/a");
    defer explicit.deinit();

    // Normalising these together would need a scheme-to-default-port table, which
    // is per-scheme URL knowledge this type exists to avoid. The cost is that they
    // are two nodes over one resource.
    try std.testing.expectEqual(@as(?u16, null), implicit.port());
    try std.testing.expectEqual(@as(?u16, 443), explicit.port().?);
    try std.testing.expect(!implicit.eql(&explicit));
}

test "node url never decodes a query" {
    const allocator = std.testing.allocator;
    var node = try mod.NodeUrl.init(allocator, "http://example.com/a?k=x%26y");
    defer node.deinit();

    // Decoding and re-encoding would fold `%26` into a bare `&`, re-spelling one
    // parameter whose value contains an ampersand as two parameters. Only the
    // server can interpret a query, so it is transmitted exactly as written.
    try std.testing.expectEqualStrings("k=x%26y", node.query().?);
    try std.testing.expectEqualStrings("http://example.com/a?k=x%26y", node.text);
    try std.testing.expectEqualStrings("http://example.com/a?k=x%26y", node.absoluteString());
}

test "node url rejects a port or a query on a local scheme" {
    const allocator = std.testing.allocator;

    // These succeed today with the component silently dropped, so both spellings
    // resolve to one asset while reading as two addresses. Refusing them turns a
    // silent aliasing bug into an error at the one point it is cheap to catch.
    for ([_][]const u8{
        "file:///tmp/a?b=1",
        "memory:///k?x=1",
        "file://host:8080/tmp/a",
        "container://localhost:99/app.json",
        "bundle:///Reference.json?v=2",
    }) |text| {
        try std.testing.expectError(mod.StorageError.InvalidUrl, mod.NodeUrl.init(allocator, text));
    }
}

test "node url rejects userinfo and a fragment on every scheme" {
    const allocator = std.testing.allocator;

    // Userinfo: carrying it would put a credential in the stored address, and
    // stripping it would send an unauthenticated request that fails later as a
    // rejection the caller cannot explain. Fragment: never transmitted at all, so
    // carrying one would buy a distinction no request can express.
    for ([_][]const u8{
        "https://user:pw@example.com/a",
        "https://user@example.com/a",
        "file://user@host/tmp/a",
        "memory:///a#b.json",
        "https://example.com/a#section",
    }) |text| {
        try std.testing.expectError(mod.StorageError.InvalidUrl, mod.NodeUrl.init(allocator, text));
    }
}

test "node url still accepts an escaped delimiter as a path character" {
    const allocator = std.testing.allocator;

    // The rejections above are about real delimiters. An escaped one is a
    // character in a key and has to keep working, or a file named `a?b.json`
    // becomes unaddressable.
    var node = try mod.NodeUrl.init(allocator, "memory:///a%23b%3Fc.json");
    defer node.deinit();
    try std.testing.expectEqualStrings("a#b?c.json", node.path());
    try std.testing.expectEqual(@as(?[]const u8, null), node.query());
}

test "node url treats a bare path as a path, delimiters and all" {
    const allocator = std.testing.allocator;

    // Nothing parsed, so there are no components to refuse: a `?` here is a
    // character in a filename rather than a delimiter, which is the behaviour a
    // caller passing a filesystem path expects.
    var node = try mod.NodeUrl.init(allocator, "/tmp/a?b=1");
    defer node.deinit();
    try std.testing.expectEqual(mod.Scheme.file, node.scheme());
    try std.testing.expectEqualStrings("tmp/a?b=1", node.path());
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

test "a host escaping url syntax is refused rather than re-spelled as it" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{
        "https://tok%3Asecret%40api.example.com/x",
        "http://evil.com%2F.good.com/x",
        "http://h%3A8080/x",
        "memory://a%40b/x",
        "http://a%20b/x",
    }) |text| {
        try std.testing.expectError(mod.StorageError.InvalidUrl, mod.NodeUrl.init(allocator, text));
    }
}

test "an ipv6 literal keeps its brackets and survives a round trip" {
    const allocator = std.testing.allocator;
    var url = try mod.NodeUrl.init(allocator, "http://[::1]:8080/a b");
    defer url.deinit();
    try std.testing.expectEqualStrings("http://[::1]:8080/a%20b", url.text);
    try std.testing.expectEqualStrings("[::1]", url.host());

    var again = try mod.NodeUrl.init(allocator, url.text);
    defer again.deinit();
    try std.testing.expectEqualStrings(url.text, again.text);
    try std.testing.expectEqual(url.port(), again.port());
}

test "a query carrying a space or a control byte is refused" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{
        "http://h/p?a=1 HTTP/1.1\r\nX-Injected: yes\r\n\r\nGET /second",
        "http://h/p?a=b c",
        "http://h/p?a=\x7f",
    }) |text| {
        try std.testing.expectError(mod.StorageError.InvalidUrl, mod.NodeUrl.init(allocator, text));
    }
    var kept = try mod.NodeUrl.init(allocator, "http://h/p?a=x%26y&b=%20");
    defer kept.deinit();
    try std.testing.expectEqualStrings("a=x%26y&b=%20", kept.query().?);
}

test "a canonical address parses back to the same components" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{
        "https://api.example.com:8443/a%20b/c?x=1",
        "memory://tenant/dir/file.json",
        "file:///tmp/100%25 real.txt",
        "container:///settings.json",
        "http://[2001:db8::1]/x",
    }) |text| {
        var first = try mod.NodeUrl.init(allocator, text);
        defer first.deinit();
        var second = try mod.NodeUrl.init(allocator, first.text);
        defer second.deinit();
        try std.testing.expectEqualStrings(first.text, second.text);
        try std.testing.expectEqualStrings(first.host(), second.host());
        try std.testing.expectEqualStrings(first.path(), second.path());
        try std.testing.expectEqual(first.port(), second.port());
    }
}

test "a text claiming a scheme is refused when it does not parse" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{ "https://host:99999/upload", "http://:80/x", "memory://k:abc/x" }) |text| {
        try std.testing.expectError(mod.StorageError.InvalidUrl, mod.NodeUrl.init(allocator, text));
    }
    // A path that never claimed to be a URL still addresses a file.
    var bare = try mod.NodeUrl.init(allocator, "notes/100%25 done.txt");
    defer bare.deinit();
    try std.testing.expectEqual(mod.Scheme.file, bare.scheme());
}

test "an escaped delimiter and the delimiter itself are two identities" {
    const allocator = std.testing.allocator;
    var escaped = try mod.NodeUrl.init(allocator, "http://h/a%3Fb");
    defer escaped.deinit();
    var query = try mod.NodeUrl.init(allocator, "http://h/a?b");
    defer query.deinit();
    try std.testing.expect(!escaped.eql(&query));
    try std.testing.expect(escaped.hash() != query.hash());

    var spaced = try mod.NodeUrl.init(allocator, "http://h/a b");
    defer spaced.deinit();
    var encoded = try mod.NodeUrl.init(allocator, "http://h/a%20b");
    defer encoded.deinit();
    try std.testing.expect(spaced.eql(&encoded));
    try std.testing.expectEqual(spaced.hash(), encoded.hash());
}

test "a windows drive path is read as a path, not as a scheme" {
    const allocator = std.testing.allocator;

    // Once `C` was the scheme and `/Users/me/a b.json` the path, so the drive was
    // lost and the address resolved on the working directory's.
    var backslashed = try mod.NodeUrl.initOn(allocator, "C:\\Users\\me\\a b.json", true);
    defer backslashed.deinit();
    try std.testing.expectEqual(mod.Scheme.file, backslashed.scheme());
    try std.testing.expectEqualStrings("C:/Users/me/a b.json", backslashed.path());
    try std.testing.expectEqualStrings("file://localhost/C:/Users/me/a%20b.json", backslashed.text);

    // A `%` in a name is a character, as it is for `initPath`.
    var literal = try mod.NodeUrl.initOn(allocator, "C:/data/100%.txt", true);
    defer literal.deinit();
    try std.testing.expectEqualStrings("C:/data/100%.txt", literal.path());

    var directory = try mod.NodeUrl.initOn(allocator, "D:\\cache\\", true);
    defer directory.deinit();
    try std.testing.expect(directory.isDirectory());
}

test "a windows unc path names its server in the authority" {
    const allocator = std.testing.allocator;
    var spelled: std.Io.Writer.Allocating = .init(allocator);
    defer spelled.deinit();
    try mod.NodeUrl.writePathUrlOn(&spelled.writer, "file", "\\\\fileserver\\share\\100% real.txt", false, true);
    try std.testing.expectEqualStrings("file://fileserver/share/100%25%20real.txt", spelled.written());

    var parsed = try mod.NodeUrl.init(allocator, spelled.written());
    defer parsed.deinit();
    try std.testing.expectEqualStrings("fileserver", parsed.host());
    try std.testing.expectEqualStrings("share/100% real.txt", parsed.path());

    // The device prefixes name no server.
    try std.testing.expectEqual(@as(?UncPath, null), mod.NodeUrl.uncPath("\\\\?\\C:\\x"));
    try std.testing.expectEqual(@as(?UncPath, null), mod.NodeUrl.uncPath("\\\\.\\pipe\\x"));
    // And off Windows a leading pair of slashes is just a path.
    spelled.clearRetainingCapacity();
    try mod.NodeUrl.writePathUrlOn(&spelled.writer, "file", "//not/a/server", false, false);
    try std.testing.expectEqualStrings("file:///not/a/server", spelled.written());
}
