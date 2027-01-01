const std = @import("std");

/// Content types inferred from a path extension.
///
/// Replaces Swift's `UTType(filenameExtension:)`, which has no Zig equivalent.
/// Deliberately small — the extensions this package actually stores, not a
/// vendored MIME database. A compile-time invariant, so it lives in code rather
/// than configuration.
pub const Mime = struct {
    const Self = @This();

    /// Returned when the extension is absent or unrecognised, matching Swift's
    /// fallback.
    pub const default: []const u8 = "application/octet-stream";

    /// Extension (lowercase, no dot) to MIME type.
    const table = std.StaticStringMap([]const u8).initComptime(.{
        .{ "json", "application/json" },
        .{ "txt", "text/plain" },
        .{ "md", "text/markdown" },
        .{ "plist", "application/x-plist" },
        .{ "png", "image/png" },
        .{ "jpg", "image/jpeg" },
        .{ "jpeg", "image/jpeg" },
        .{ "pdf", "application/pdf" },
        .{ "zip", "application/zip" },
        .{ "sqlite", "application/vnd.sqlite3" },
    });

    /// Longest extension the table holds; anything longer cannot match, so the
    /// case-folding buffer never needs to grow.
    const extension_max: usize = 8;

    /// Reports the MIME type a bare extension names.
    ///
    /// Matching is case-insensitive, because a filename's case is the user's and
    /// not the format's, and the table is deliberately small — the extensions this
    /// package stores rather than a vendored MIME database. An absent, overlong, or
    /// unrecognised extension is never an error: it resolves to `default`, so a
    /// caller always has a content type to record.
    ///
    /// - `extension`: The extension, without a leading dot.
    /// - Returns: The MIME type, or `application/octet-stream` when unrecognised.
    pub fn forExtension(extension: []const u8) []const u8 {
        if (extension.len == 0 or extension.len > Self.extension_max) {
            return Self.default;
        }
        var folded: [Self.extension_max]u8 = undefined;
        const lowered = std.ascii.lowerString(folded[0..extension.len], extension);
        return Self.table.get(lowered) orelse Self.default;
    }

    /// Reports the MIME type a path's extension names.
    ///
    /// This is what a node answers with when the caller states no content type of
    /// its own. A dot in a directory component does not count, and a leading-dot
    /// filename (`.gitignore`) is a name rather than an extension — both matching
    /// how the Swift package reads `URL.pathExtension`. A path with no usable
    /// extension resolves to `default` rather than failing.
    ///
    /// - `path`: The path whose extension is inspected.
    /// - Returns: The MIME type, or `application/octet-stream` when unrecognised.
    pub fn forPath(path: []const u8) []const u8 {
        const slash = std.mem.findScalarLast(u8, path, '/');
        const name = if (slash) |index| path[index + 1 ..] else path;
        const dot = std.mem.findScalarLast(u8, name, '.') orelse return Self.default;
        if (dot == 0) {
            return Self.default;
        }
        return Self.forExtension(name[dot + 1 ..]);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "mime resolves known extensions" {
    const mod = @import("module.zig");
    try std.testing.expectEqualStrings("application/json", mod.Mime.forExtension("json"));
    try std.testing.expectEqualStrings("image/jpeg", mod.Mime.forExtension("jpeg"));
}

test "mime extension lookup is case insensitive" {
    const mod = @import("module.zig");
    try std.testing.expectEqualStrings("application/json", mod.Mime.forExtension("JSON"));
}

test "mime falls back for unknown and absent extensions" {
    const mod = @import("module.zig");
    try std.testing.expectEqualStrings(mod.Mime.default, mod.Mime.forExtension("xyz"));
    try std.testing.expectEqualStrings(mod.Mime.default, mod.Mime.forExtension(""));
    try std.testing.expectEqualStrings(mod.Mime.default, mod.Mime.forExtension("averylongextension"));
}

test "mime reads the extension off a path" {
    const mod = @import("module.zig");
    try std.testing.expectEqualStrings("application/json", mod.Mime.forPath("a/b/c.json"));
    try std.testing.expectEqualStrings("text/plain", mod.Mime.forPath("notes.txt"));
    try std.testing.expectEqualStrings(mod.Mime.default, mod.Mime.forPath("a/b/c"));
}

test "mime ignores dots in directory components" {
    const mod = @import("module.zig");
    try std.testing.expectEqualStrings(mod.Mime.default, mod.Mime.forPath("v1.2/data"));
}

test "mime treats a leading dot as a name, not an extension" {
    const mod = @import("module.zig");
    try std.testing.expectEqualStrings(mod.Mime.default, mod.Mime.forPath(".gitignore"));
    try std.testing.expectEqualStrings(mod.Mime.default, mod.Mime.forPath("a/b/.gitignore"));
}
