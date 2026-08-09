const std = @import("std");
const log = std.log.scoped(.zigstorage_container_backend);
const mod = @import("module.zig");

/// The `container://` backend: a resolver over the local application container.
///
/// A container is local by definition, so the host is empty or `localhost`; any
/// other host is rejected. The first path component names a well-known base
/// directory — only `Application Support` — and the rest append beneath it:
/// `container:///Application Support/Code/settings.json` resolves to
/// `~/Library/Application Support/Code/settings.json` on macOS.
///
/// **`Application Support` is the portable token**, not a macOS-only spelling.
/// One URL resolves correctly on all three platforms, which is the entire reason
/// this scheme exists instead of `file://`.
///
/// Stateless apart from its configuration: it resolves the address to a real
/// `file://` node and forwards every operation to the file backend, inheriting
/// atomic creates, positional reads, and parent-directory creation with no
/// duplicated I/O. The resolved `file://` path may surface in a thrown error, and
/// `enumerate` yields `file://` URLs — both accepted, and both true of the Swift
/// package.
pub const ContainerBackend = struct {
    const Self = @This();

    /// The scheme this backend owns.
    pub const scheme: mod.Scheme = .container;

    /// The only base directory recognised, on every platform.
    pub const base_token: []const u8 = "Application Support";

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
    /// Overrides the resolved base directory, owned.
    ///
    /// This is the test seam matching Swift's `init(applicationSupport:)`, and how
    /// the FFI honours a per-instance override: a node owns its backend, so writing
    /// the override here cannot affect any other node. Owned rather than borrowed
    /// because it has to outlive the call that set it — a session spans several.
    root: ?[]const u8 = null,
    /// Whether `root` was allocated here and must be freed.
    owns_root: bool = false,

    /// Create a backend that resolves its base directory from `environ`.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `environ`: Process environment the base directory is resolved from.
    /// - Returns: The initialised value.
    pub fn init(allocator: std.mem.Allocator, environ: std.process.Environ) Self {
        return .{ .allocator = allocator, .environ = environ, .file = .init(allocator) };
    }

    /// A backend pinned to an explicit base directory, bypassing the environment.
    ///
    /// - `allocator`: Allocator to draw from.
    /// - `root`: Base directory to resolve against.
    /// - Returns: The initialised value.
    pub fn initRooted(allocator: std.mem.Allocator, root: []const u8) Self {
        return .{
            .allocator = allocator,
            .environ = .{ .block = .empty },
            .file = .init(allocator),
            .root = root,
        };
    }

    /// Replace the base directory this backend resolves against.
    ///
    /// The override lasts until it is replaced again, so it holds across a session's
    /// `open`, appends, and `save`. `path` need not outlive the call.
    ///
    /// - `path`: The base directory to resolve against.
    pub fn setRoot(self: *Self, path: []const u8) mod.StorageError!void {
        // Copied so the value outlives the caller's buffer, which for the FFI is a
        // C string that may be freed the moment the submitting call returns.
        const copy = try self.allocator.dupe(u8, path);
        if (self.owns_root) if (self.root) |old| self.allocator.free(old);
        self.root = copy;
        self.owns_root = true;
    }

    /// Release the backend, the file backend it forwards through, and any owned
    /// base-directory override.
    pub fn deinit(self: *Self) void {
        if (self.owns_root) if (self.root) |old| self.allocator.free(old);
        self.owns_root = false;
        self.root = null;
        self.file.deinit();
    }

    /// Read up to `range` bytes of the resolved asset.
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

    /// Write up to `range` bytes of the resolved asset into `writer`.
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

    /// Begin a replacement of the resolved asset, staged until `save` commits it.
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

    /// End the write session without committing it, leaving the asset untouched.
    ///
    /// - `io`: I/O implementation the operation runs under.
    pub fn close(self: *Self, io: std.Io) void {
        self.file.close(io);
    }

    /// Whether a replacement is staged and awaiting `save`.
    /// - Returns: Whether a session is open.
    pub fn isOpen(self: *const Self) bool {
        return self.file.isOpen();
    }

    /// Overwrite part of the resolved asset, which must already exist.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to overwrite.
    /// - `bytes`: The contents to lay down.
    /// - `offset`: Where the overwrite starts.
    /// - `length`: How much of `bytes` to use.
    pub fn write(self: *Self, io: std.Io, node: *mod.Node, bytes: []const u8, offset: u64, length: u64) mod.StorageError!void {
        // A staged session already holds the resolved destination, and the file
        // backend ignores the node it is handed while one is open — so resolving
        // again would allocate and re-read the environment for nothing.
        if (self.file.isOpen()) return self.file.write(io, node, bytes, offset, length);

        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.write(io, &resolved, bytes, offset, length);
    }

    /// Append to the resolved asset, which must already exist.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to extend.
    /// - `bytes`: The bytes to append.
    pub fn append(self: *Self, io: std.Io, node: *mod.Node, bytes: []const u8) mod.StorageError!void {
        // A staged session already holds the resolved destination, and the file
        // backend ignores the node it is handed while one is open — so resolving
        // again would allocate and re-read the environment for nothing.
        if (self.file.isOpen()) return self.file.append(io, node, bytes);

        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.append(io, &resolved, bytes);
    }

    /// Shrink the resolved asset. Never extends.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to shrink.
    /// - `length`: The size to shrink to.
    pub fn truncate(self: *Self, io: std.Io, node: *mod.Node, length: u64) mod.StorageError!void {
        // A staged session already holds the resolved destination, and the file
        // backend ignores the node it is handed while one is open — so resolving
        // again would allocate and re-read the environment for nothing.
        if (self.file.isOpen()) return self.file.truncate(io, node, length);

        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.truncate(io, &resolved, length);
    }

    /// Commit a staged replacement, or make the resolved asset durable when none
    /// is staged.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to commit or make durable.
    pub fn save(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        // A staged session already holds the resolved destination, and the file
        // backend ignores the node it is handed while one is open — so resolving
        // again would allocate and re-read the environment for nothing.
        if (self.file.isOpen()) return self.file.save(io, node);

        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.save(io, &resolved);
    }

    /// Walk the resolved directory. Yields `file://` URLs, not `container://` ones.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The directory whose contents are walked.
    /// - Returns: An open walk; the caller must close it.
    pub fn enumerate(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!mod.NodeIterator {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.enumerate(io, &resolved);
    }

    /// Populate the passed `container://` node from the resolved file.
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

    /// Delete the resolved asset, failing if it is not there.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset to delete.
    pub fn remove(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!void {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.remove(io, &resolved);
    }

    /// Report whether anything exists at the resolved path.
    ///
    /// - `io`: I/O implementation the operation runs under.
    /// - `node`: The asset or directory to test for.
    /// - Returns: Whether anything exists at the address.
    pub fn exists(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!bool {
        var resolved = try self.fileNode(io, node);
        defer resolved.deinit();
        return self.file.exists(io, &resolved);
    }

    /// The `file://` node a container address resolves to. The caller deinits.
    ///
    /// - `io`: I/O implementation the resolved node carries.
    /// - `node`: The `container://` or `bundle://` address to resolve.
    /// - Returns: The resolved `file://` node; the caller must deinit it.
    fn fileNode(self: *Self, io: std.Io, node: *mod.Node) mod.StorageError!mod.Node {
        const resolved = try self.resolve(node);
        defer self.allocator.free(resolved);

        const url = try std.fmt.allocPrint(self.allocator, "file://{s}", .{resolved});
        defer self.allocator.free(url);
        // The resolved node is an address carrier for `self.file`, which does the
        // work; the backend it builds for itself is an empty struct and unused.
        return mod.Node.init(self.allocator, io, .{ .block = .empty }, url);
    }

    /// Map a container address to a real filesystem path.
    ///
    /// - `node`: The address to resolve.
    /// - Returns: The resolved path, written into `buffer`.
    fn resolve(self: *Self, node: *mod.Node) mod.StorageError![]const u8 {
        if (node.host()) |host| {
            if (!std.ascii.eqlIgnoreCase(host, "localhost")) {
                log.debug("{s}:{d} :: container host must be empty or localhost [{s}]", .{
                    @src().file, @src().line, host,
                });
                return mod.StorageError.InvalidUrl;
            }
        }

        const path = node.path();
        const separator = std.mem.indexOfScalar(u8, path, '/');
        const token = if (separator) |index| path[0..index] else path;
        if (!std.mem.eql(u8, token, Self.base_token)) {
            log.debug("{s}:{d} :: unknown container base directory [{s}]", .{
                @src().file, @src().line, token,
            });
            return mod.StorageError.InvalidUrl;
        }

        const base = try self.baseDirectory();
        defer if (self.root == null) self.allocator.free(base);

        const remainder = if (separator) |index| path[index + 1 ..] else "";
        if (remainder.len == 0) return self.allocator.dupe(u8, base);
        return std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ base, remainder });
    }

    /// The base directory `Application Support` resolves to. Owned by the caller
    /// unless it is the borrowed override.
    /// - Returns: The base directory, owned by the caller unless it is the borrowed override.
    fn baseDirectory(self: *Self) mod.StorageError![]const u8 {
        if (self.root) |root| return root;

        // The layout beneath the user's home is an OS invariant, not
        // configuration, so it is a constant per platform.
        if (mod.is_windows) {
            if (self.environmentValue("APPDATA")) |appdata| return appdata;
            const profile = self.environmentValue("USERPROFILE") orelse return Self.missingHome();
            defer self.allocator.free(profile);
            return std.fmt.allocPrint(self.allocator, "{s}\\AppData\\Roaming", .{profile});
        }

        if (mod.is_darwin) {
            const home = self.environmentValue("HOME") orelse return Self.missingHome();
            defer self.allocator.free(home);
            return std.fmt.allocPrint(self.allocator, "{s}/Library/Application Support", .{home});
        }

        // Linux and the rest follow the XDG base-directory layout.
        if (self.environmentValue("XDG_DATA_HOME")) |data_home| return data_home;
        const home = self.environmentValue("HOME") orelse return Self.missingHome();
        defer self.allocator.free(home);
        return std.fmt.allocPrint(self.allocator, "{s}/.local/share", .{home});
    }

    /// An environment value, owned by the caller, or null when unset or empty.
    ///
    /// - `key`: The environment variable name.
    /// - Returns: The value, owned by the caller, or null when unset or empty.
    fn environmentValue(self: *Self, key: []const u8) ?[]const u8 {
        const value = self.environ.getAlloc(self.allocator, key) catch return null;
        if (value.len == 0) {
            self.allocator.free(value);
            return null;
        }
        return value;
    }

    /// Reject an address whose container cannot be located, the environment naming
    /// no home directory to resolve it against.
    /// - Returns: Always `InvalidUrl`.
    fn missingHome() mod.StorageError {
        log.debug("{s}:{d} :: no home directory in the environment", .{ @src().file, @src().line });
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
            log.warn("{s}:{d} :: leaked temp dir [{t}]", .{ @src().file, @src().line, err });
        };
        self.allocator.free(self.path);
    }
};

/// A stand-in environment, so resolution can be tested without reading the real
/// one or touching the developer's home directory.
///
/// - `entries`: Environment entries, NUL-terminated.
/// - Returns: A stand-in environment.
fn fakeEnviron(comptime entries: [:null]const ?[*:0]const u8) std.process.Environ {
    return .{ .block = .{ .slice = entries } };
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
        "container:///Application Support",
    );
}

test "container backend accepts an empty host and localhost" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try TempDirectory.init(allocator, io, "container-host");
    defer temp.deinit();

    var backend = mod.ContainerBackend.initRooted(allocator, temp.path);
    defer backend.deinit();

    var empty_host = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container:///Application Support/a.json");
    defer empty_host.deinit();
    try backend.open(io, &empty_host);
    try backend.append(io, &empty_host, "{}");
    try backend.save(io, &empty_host);

    var local = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container://localhost/Application Support/a.json");
    defer local.deinit();
    try std.testing.expect(try backend.exists(io, &local));

    var upper = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container://LOCALHOST/Application Support/a.json");
    defer upper.deinit();
    try std.testing.expect(try backend.exists(io, &upper));
}

test "container backend rejects a remote host" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var backend = mod.ContainerBackend.initRooted(allocator, "/tmp");
    defer backend.deinit();

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container://example.com/Application Support/a.json");
    defer node.deinit();

    try std.testing.expectError(mod.StorageError.InvalidUrl, backend.exists(io, &node));
}

test "container backend rejects an unknown base directory" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var backend = mod.ContainerBackend.initRooted(allocator, "/tmp");
    defer backend.deinit();

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container:///Caches/a.json");
    defer node.deinit();

    try std.testing.expectError(mod.StorageError.InvalidUrl, backend.exists(io, &node));
}

test "container backend resolves the percent-encoded spelling identically" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try TempDirectory.init(allocator, io, "container-encoded");
    defer temp.deinit();

    var backend = mod.ContainerBackend.initRooted(allocator, temp.path);
    defer backend.deinit();

    var encoded = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container:///Application%20Support/enc.json");
    defer encoded.deinit();
    try backend.open(io, &encoded);
    try backend.append(io, &encoded, "{}");
    try backend.save(io, &encoded);

    // The token is matched after decoding, so both spellings address one file.
    var raw = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container:///Application Support/enc.json");
    defer raw.deinit();
    try std.testing.expect(try backend.exists(io, &raw));
}

test "container backend copies attributes back onto the container node" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try TempDirectory.init(allocator, io, "container-attrs");
    defer temp.deinit();

    var backend = mod.ContainerBackend.initRooted(allocator, temp.path);
    defer backend.deinit();

    var node = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container:///Application Support/attrs.json");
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

    var asset = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container:///Application Support/walk/one.json");
    defer asset.deinit();
    try backend.open(io, &asset);
    try backend.append(io, &asset, "{}");
    try backend.save(io, &asset);

    var directory = try mod.Node.init(allocator, std.testing.io, .{ .block = .empty }, "container:///Application Support/walk/");
    defer directory.deinit();
    var iterator = try backend.enumerate(io, &directory);
    defer iterator.close();

    const url = (try iterator.next()).?;
    // The container node resolves to a real path, so the walk reports `file://`.
    try std.testing.expect(std.mem.startsWith(u8, url, "file://"));
    try std.testing.expect(std.mem.endsWith(u8, url, "one.json"));
}

test "container backend derives the base directory from the environment" {
    const allocator = std.testing.allocator;

    var backend = mod.ContainerBackend.init(
        allocator,
        fakeEnviron(&.{ "HOME=/home/tester", "XDG_DATA_HOME=/home/tester/.local/share" }),
    );
    defer backend.deinit();

    const base = try backend.baseDirectory();
    defer allocator.free(base);

    const expected = if (mod.is_darwin)
        "/home/tester/Library/Application Support"
    else if (mod.is_windows)
        ""
    else
        "/home/tester/.local/share";

    if (!mod.is_windows) try std.testing.expectEqualStrings(expected, base);
}

test "container backend fails cleanly with no home in the environment" {
    const allocator = std.testing.allocator;

    var backend = mod.ContainerBackend.init(allocator, fakeEnviron(&.{}));
    defer backend.deinit();

    try std.testing.expectError(mod.StorageError.InvalidUrl, backend.baseDirectory());
}
