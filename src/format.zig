const std = @import("std");

/// The serialization formats a node's bytes can carry.
///
/// A taxonomy of identifiers only — no methods. The concrete persistence for a
/// format lives in its own type, which is what callers use directly.
///
/// The Swift package declares six cases and implements one; the unimplemented
/// five are promises the package does not keep, so only `.json` is carried over.
/// `.zon` is this port's own addition, for Zig programs' configuration.
/// Adding a format is a case here plus a new type, exactly as before.
pub const Format = enum {
    /// JSON — implemented by `JsonFormat`.
    json,

    /// ZON, Zig Object Notation — implemented by `ZonFormat`.
    zon,

    /// Names the file extension this format conventionally uses.
    ///
    /// The single place the convention is written down, so naming a file and
    /// recognising one cannot disagree.
    /// - Returns: The extension, without a leading dot.
    pub fn extension(self: Format) []const u8 {
        return @tagName(self);
    }

    /// Reports the format a path's extension implies.
    ///
    /// The inverse of `extension`, for deciding how to read an asset whose format
    /// the caller did not state. A dot inside a directory component does not count,
    /// and a leading-dot filename such as `.json` is a name rather than an
    /// extension, so neither is mistaken for a format.
    ///
    /// - `path`: The path whose extension is inspected.
    /// - Returns: The format, or null when the extension names none.
    pub fn fromPath(path: []const u8) ?Format {
        const slash = std.mem.findScalarLast(u8, path, '/');
        const name = if (slash) |index| path[index + 1 ..] else path;
        const dot = std.mem.findScalarLast(u8, name, '.') orelse return null;
        if (dot == 0) {
            return null;
        }
        return std.meta.stringToEnum(Format, name[dot + 1 ..]);
    }
};

// -----------------------------------------------------------------------------
// Unit Tests

test "format names its extension" {
    const mod = @import("module.zig");
    try std.testing.expectEqualStrings("json", mod.Format.json.extension());
    try std.testing.expectEqualStrings("zon", mod.Format.zon.extension());
}

test "format reads an extension off a path" {
    const mod = @import("module.zig");
    try std.testing.expectEqual(mod.Format.json, mod.Format.fromPath("a/b/c.json").?);
    try std.testing.expectEqual(mod.Format.zon, mod.Format.fromPath("zgit/settings.zon").?);
    try std.testing.expectEqual(@as(?mod.Format, null), mod.Format.fromPath("a/b/c.txt"));
    try std.testing.expectEqual(@as(?mod.Format, null), mod.Format.fromPath("plain"));
    try std.testing.expectEqual(@as(?mod.Format, null), mod.Format.fromPath(".json"));
}
