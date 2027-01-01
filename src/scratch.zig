const std = @import("std");
const mod = @import("module.zig");

/// A temporary directory for tests that address real files, by its real path.
///
/// Test-only, and exported from the barrel only because the tests in every file
/// that touches disk share it. A real path rather than the handle `TmpDir` gives,
/// because a node is built from an address: on macOS the temporary directory sits
/// behind a `/var` → `/private/var` link, which resolution and confinement see
/// through.
pub const Scratch = struct {
    const Self = @This();

    /// The directory itself, for the tests that lay files out through its handle.
    tmp: std.testing.TmpDir,
    /// The directory's real path, owned; sentinel-terminated, as it was allocated.
    base: [:0]u8,

    /// Makes the directory.
    ///
    /// - Returns: The scratch directory; the caller calls `deinit`.
    pub fn init() !Self {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const base = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        return Self{ .tmp = tmp, .base = base };
    }

    /// Removes the directory and frees its path.
    pub fn deinit(self: *Self) void {
        std.testing.allocator.free(self.base);
        self.tmp.cleanup();
    }

    /// Joins a name onto the directory.
    ///
    /// - `name`: The name, which may name a path beneath the directory.
    /// - Returns: The path, owned by the testing allocator.
    pub fn path(self: *const Self, name: []const u8) ![]u8 {
        return std.Io.Dir.path.join(std.testing.allocator, &.{ self.base, name });
    }

    /// Spells a `file://` address beneath the directory.
    ///
    /// The directory's path is escaped as `Node.initPath` escapes one; `rest` is
    /// appended as it stands, so it is URL text and an escape in it stays one. Empty
    /// `rest` names the directory itself, without a trailing slash.
    ///
    /// - `rest`: The URL path beneath the directory, or empty.
    /// - Returns: The address, owned by the testing allocator.
    pub fn url(self: *const Self, rest: []const u8) ![]u8 {
        var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
        errdefer text.deinit();
        try mod.NodeUrl.writeFileUrl(&text.writer, self.base, false);
        if (rest.len > 0) {
            try text.writer.writeByte('/');
            try text.writer.writeAll(rest);
        }
        return text.toOwnedSlice();
    }

    /// Addresses a name in the directory as a file node.
    ///
    /// - `name`: The name, which may name a path beneath the directory.
    /// - Returns: The node, built with the testing allocator; the caller calls `deinit`.
    pub fn node(self: *const Self, name: []const u8) !mod.Node {
        const joined = try self.path(name);
        defer std.testing.allocator.free(joined);
        return mod.Node.initPath(std.testing.allocator, std.testing.io, .{ .block = .empty }, joined);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "scratch addresses a file beneath its directory" {
    var scratch = try mod.Scratch.init();
    defer scratch.deinit();

    var node = try scratch.node("a b.txt");
    defer node.deinit();
    var source: std.Io.Reader = .fixed("scratch");
    try node.streamFrom(&source);

    const stored = try scratch.tmp.dir.readFileAlloc(std.testing.io, "a b.txt", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(stored);
    try std.testing.expectEqualStrings("scratch", stored);
}
